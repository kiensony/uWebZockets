"""Exercise real release inputs and mutations without writing to the checkout."""

import json
from pathlib import Path
import re
from shutil import copyfile
import subprocess
from tempfile import TemporaryDirectory
from unittest import FunctionTestCase, TestSuite, TextTestRunner

import yaml

import security_boundaries as gate


ROOT = Path(__file__).resolve().parents[1]
REGISTER = (ROOT / "docs/security_boundaries.md").read_text()
POLICY = (ROOT / "SECURITY.md").read_text()
ROW = next(line for line in REGISTER.splitlines() if line.startswith("| SB-07 |"))


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def rejected(check, *args):
    try:
        check(*args)
    except ValueError as error:
        require(str(error), "missing failure diagnostic")
        return
    raise AssertionError(f"{check.__name__} accepted invalid input")


def test_checkout():
    result = subprocess.run(
        ["sh", ROOT / "scripts/check_security_boundaries.sh"],
        cwd=ROOT.parent, capture_output=True, text=True, check=False,
    )
    require(result.returncode == 0, result.stderr)
    for name in ("SECURITY.md", "README.md", "AGENTS.md", "CONTRIBUTE.md", "CI_CD_PIPELINE.md"):
        require("](docs/security_boundaries.md)" in (ROOT / name).read_text(), name)


def test_workflows():
    for name, job, command in (
        ("lint", "fmt", "sh scripts/check_security_boundaries.sh"),
        ("publish", "verify", "sh scripts/check_security_boundaries.sh"),
        ("windows", "runtime_tests", "zig build test-unit -Dtest-filter=iocp-retire --summary all --test-timeout 120s"),
        ("windows", "runtime_tests", "zig build iocp-accept-error --summary all"),
        ("windows", "runtime_tests", "bash scripts/check_event_loop.sh iocp"),
        ("macos", "runtime_tests", "bash scripts/check_event_loop.sh kqueue"),
        ("macos", "intel_runtime_tests", "bash scripts/check_event_loop.sh kqueue"),
        ("test", "debug", 'nix develop "path:." -c bash scripts/check_event_loop.sh linux'),
        ("test", "asan-ubsan", 'nix develop "path:." -c bash scripts/check_event_loop.sh sanitize'),
        ("publish", "verify", 'nix develop "path:." -c bash scripts/check_event_loop.sh linux'),
        ("publish", "verify", 'nix develop "path:." -c bash scripts/check_event_loop.sh sanitize'),
        ("lint", "fmt", "bash scripts/test_event_loop.sh"),
        ("lint", "fmt", "bash scripts/http3_compliance/test_qlog.sh"),
        ("lint", "fmt", "sh scripts/test_libxev_fork.sh"),
    ):
        source = (ROOT / f".github/workflows/{name}.yml").read_text()
        jobs = yaml.load(source, Loader=yaml.BaseLoader)["jobs"]
        steps = [
            step for step in jobs[job]["steps"] for line in step.get("run", "").splitlines()
            if line == command or (name == "windows" and line.startswith(command + " "))
        ]
        require(len(steps) == 1, f"{name} must run {command} exactly once")
        for item in (jobs[job], steps[0]):
            require("if" not in item and "continue-on-error" not in item, f"{name} must require {command}")
        if name == "publish":
            require(job in jobs["release"]["needs"], "release must require verification")
        if "iocp-retire" in command:
            check_iocp_step(steps[0])


def check_iocp_step(step):
    # Zig returns success for a filter that selects zero tests.
    require(step["shell"] == "bash", "the IOCP summary check needs Bash pipefail")
    for count, exit_code, passes in (
        ("", 0, False), ("8/8", 0, False), ("9/10", 0, False),
        ("9/9", 1, False), ("9/9", 0, False), ("10/11", 0, False),
        ("10/10", 1, False), ("10/10", 0, True), ("11/11", 0, True),
    ):
        summary = "Build Summary: 53/53 steps succeeded"
        if count:
            summary += f"; {count} tests passed"
        # A cached test step also reports only the number of build steps.
        mock = """
GITHUB_RUN_ID=42
GITHUB_RUN_ATTEMPT=3
zig() {
    case "$*" in
        *--build-id=0x000000000000002a0000000000000003*) cat >&2 ;;
        *) echo 'Build Summary: 53/53 steps succeeded' >&2 ;;
    esac
    return %d
}
""" % exit_code
        with TemporaryDirectory() as directory:
            result = subprocess.run(["bash", "-eo", "pipefail", "-c", mock + step["run"]],
                                    input=summary + "\r\n", text=True, capture_output=True, cwd=directory)
        require((result.returncode == 0) == passes, f"incorrect IOCP result for {count}, exit {exit_code}")


def test_dependency_inventory():
    bom = json.loads((ROOT / "docs/security/sbom.json").read_text())
    require(bom["bomFormat"] == "CycloneDX" and bom["specVersion"] == "1.6", "wrong SBOM format")
    components = {item["bom-ref"]: item for item in bom["components"]}
    require(len(components) == len(bom["components"]), "duplicate component")
    pins = json.loads((ROOT / "build.zig.zon.json").read_text())
    for key, pin in pins.items():
        name = pin["name"]
        component = components[name]
        values = [prop["value"] for prop in component["properties"]]
        require(component["licenses"] and key in values and pin["hash"] in values, name)
        require(pin["url"] in [ref["url"] for ref in component["externalReferences"]], name)
    require(components["h1spec"]["scope"] == "excluded", "h1spec is test-only")
    require("licenses" not in components["h1spec"], "h1spec license remains unverified")
    for name in ("sqlite", "unicode", "fiat-crypto"):
        require(components[name]["licenses"], name)
    edges = {item["ref"]: item["dependsOn"] for item in bom["dependencies"]}
    require("zslay" in edges["tachyon"], "missing zslay")
    require("fiat-crypto" in edges["boringssl"], "missing Fiat")
    for child in ("xxhash", "rapidhash", "minmax", "windows-queue"):
        require(child in edges["lsquic"] and components[child]["licenses"], child)
    require("musl-queue" in edges["lshpack"], "missing musl queue header")
    notice = (ROOT / "licenses/vendor/lsquic_components.txt").read_text()
    for owner in ("Copyright (C) 2012-2014, Yann Collet.", "Copyright (C) 2024 Nicolas De Carli",
                  "Copyright 2017, Google Inc.", "The Regents of the University of California.  All rights reserved."):
        require(owner in notice, f"missing notice for {owner}")
    require("h1spec" not in edges[bom["metadata"]["component"]["bom-ref"]], "h1spec shipped")


def test_pin_drift():
    from security_inventory import verify_views

    views = [(ROOT / ("build.zig.zon" + suffix)).read_text() for suffix in ("", ".txt", ".nix")]
    pins = json.loads((ROOT / "build.zig.zon.json").read_text())
    verify_views(*views, pins)
    revision = next(pin["url"].split("#")[1] for pin in pins.values() if pin["name"] == "tachyon")
    for index, view in enumerate(views):
        changed = views.copy()
        changed[index] = view.replace(revision, "0" * 40)
        rejected(verify_views, *changed, pins)
    rejected(verify_views, *views, {})
    duplicate = dict(pins, extra=next(iter(pins.values())))
    rejected(verify_views, *views, duplicate)
    extra = views[0].replace(".dependencies = .{", '.dependencies = .{\n        .other = .{ .path = "other" },')
    rejected(verify_views, extra, *views[1:], pins)
    extra_nix = views[2].replace("packages = {", 'packages = {\n    "other" = localSource;')
    rejected(verify_views, views[0], views[1], extra_nix, pins)


def test_patch_bump():
    inputs = (
        "scripts/bump_version.sh", "scripts/check_release_version.sh", "build.zig", "build.zig.zon",
        "src/version.zig", "flake.nix", "include/uWebZockets.h", "tests/c_api/header_cpp.cc",
        "tests/c_api/smoke.c", "tests/observability-test/dev_log_tests.zig", "CODEBASE.md",
        "README.md", "CHANGELOG.md", "examples/readme_examples_test.md", "docs/mcp.md",
        "docs/modules.md", "docs/security/sbom.json",
    )
    with TemporaryDirectory() as directory:
        root = Path(directory)
        for name in inputs:
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            copyfile(ROOT / name, root / name)
        path = root / "docs/security/sbom.json"
        expected = json.loads(path.read_text())
        component = expected["metadata"]["component"]
        base, patch = component["version"].rsplit(".", 1)
        version = f"{base}.{int(patch) + 1}"
        component["version"] = version
        subprocess.run(["sh", "scripts/bump_version.sh", version], cwd=root, check=True, capture_output=True)
        require(json.loads(path.read_text()) == expected, "bump must update only the SBOM project version")
        for name in ("docs/modules.md", "docs/mcp.md", "docs/security/sbom.json"):
            current = (root / name).read_bytes()
            require(version.encode() in current, f"{name} was not bumped")
            copyfile(ROOT / name, root / name)
            check = subprocess.run(["sh", "scripts/check_release_version.sh"], cwd=root, capture_output=True)
            require(check.returncode != 0 and name.encode() in check.stderr, f"stale {name} accepted")
            (root / name).write_bytes(current)


def edit(column, value, row=ROW):
    fields = row.split("|")
    fields[column] = " " + value + " "
    return "|".join(fields)


def test_register():
    gate.validate(REGISTER, POLICY)
    for row in ("", ROW + "\n" + ROW, ROW.rstrip("|"), edit(1, "SB-99"), edit(1, "SB-7"),
                edit(1, "SB-06"), ROW + "\n" + edit(1, "SB-65").lstrip("|")):
        rejected(gate.validate, REGISTER.replace(ROW, row), POLICY)
    rejected(gate.validate, REGISTER + "\n" + edit(1, "SB-65"), POLICY)
    for column in range(1, 9):
        rejected(gate.validate, REGISTER.replace(ROW, edit(column, " ")), POLICY)
    for column, value in ((3, "Harden"), (4, "v3.9.0"), (5, "developer")):
        rejected(gate.validate, REGISTER.replace(ROW, edit(column, value)), POLICY)
    rejected(gate.validate, REGISTER.replace("| ID | Boundary |", "| ID | Claim |"), POLICY)
    separator = "| --- " * 8 + "|\n"
    rejected(gate.validate, REGISTER.replace(separator, "", 1), POLICY)
    rejected(gate.validate, REGISTER.replace(ROW, "    " + ROW), POLICY)


def test_release_map():
    plan = (ROOT / "TODO.md").read_text()
    for row in REGISTER.splitlines():
        if not row.startswith("| SB-"):
            continue
        fields = row.split("|")
        entry = next(line for line in plan.splitlines() if line.startswith(f"|{fields[1]}|"))
        require(fields[3:6] == entry.split("|")[3:6], f"release map differs for{fields[1]}")
    entry = next(line for line in plan.splitlines() if line.startswith("| SB-07 |"))
    for identifier in ("SB-07", "SB-99"):
        extra = entry.replace("| SB-07 |", f"|{identifier}|")
        rejected(gate.release_map, plan.replace(entry, entry + "\n" + extra))


def test_fields():
    # An incomplete evidence set must never suffice for closure or acceptance.
    row = edit(7, "Open", edit(6, "[tests](../tests/core-test/iocp_tests.zig)"))
    gate.validate_row([cell.strip() for cell in row.split("|")[1:-1]])
    for column, value in (
        (3, "Optional"), (4, "later"), (5, "unknown_team"), (6, "-"),
        (6, "tests pass"), (6, "[unavailable](missing.md)"), (7, "Maybe"),
        (7, "Closed"), (7, "Accept"), (8, "N/A"), (8, "later"), (8, "---"),
        (6, "[wrong section](../TODO.md#absent-section)"),
    ):
        changed = edit(column, value, row)
        rejected(gate.validate_row, [cell.strip() for cell in changed.split("|")[1:-1]])
    for column, value in ((4, ""), (8, ""), (8, "later"), (8, "2027-02-30 run the native suite")):
        changed = edit(column, value, edit(7, "Defer", row))
        rejected(gate.validate_row, [cell.strip() for cell in changed.split("|")[1:-1]])


def test_policy():
    gate.validate_policy(POLICY)
    rejected(gate.validate_policy, POLICY + "\n\n### Additional coverage (SB-99)\n")
    for claim in ("A new support promise.", "[SB-99](docs/security_boundaries.md#sb-99)",
                  "[SB-01](docs/security_boundaries.md#sb-02)"):
        rejected(gate.validate_policy, POLICY + "\n\n" + claim)
    for policy in ("", "# Security Policy", POLICY.split("## Disclosure")[0]):
        rejected(gate.validate_policy, policy)
    for heading in ("Supported versions", "Reporting a vulnerability", "Disclosure"):
        before, section = POLICY.split("## " + heading, 1)
        section, delimiter, after = section.partition("\n## ")
        wrong = section.replace("SB-05", "SB-12").replace("sb-05", "sb-12")
        rejected(gate.validate_policy, before + "## " + heading + wrong + delimiter + after)


def test_threat_model():
    model = (ROOT / "docs/security/threat_model.md").read_text()
    require("```mermaid\nflowchart " in model, "missing data flow diagram")
    seen = set()
    for line in model.splitlines():
        if not line.startswith("| SB-"):
            continue
        cells = [field.strip() for field in line.split("|")[1:-1]]
        require(len(cells) == 5 and all(cells), "incomplete threat model row")
        require("](" in cells[3] and "](" in cells[4], "detection and specification links required")
        for start, end in re.findall(r"SB-(\d+)(?: to SB-(\d+))?", cells[0]):
            seen.update(f"SB-{number:02d}" for number in range(int(start), int(end or start) + 1))
    require(seen == gate.IDS, f"threat coverage mismatch: {sorted(seen ^ gate.IDS)}")


if __name__ == "__main__":
    suite = TestSuite(FunctionTestCase(test) for test in (
        test_checkout, test_workflows, test_dependency_inventory, test_pin_drift,
        test_patch_bump, test_register, test_release_map, test_fields, test_policy, test_threat_model,
    ))
    if not TextTestRunner(verbosity=2).run(suite).wasSuccessful():
        raise SystemExit(1)
