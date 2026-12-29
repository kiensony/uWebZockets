"""Validate the policy and its Markdown register without fetching proof links."""

from datetime import date
from pathlib import Path
import re
import sys


ROOT = Path(__file__).resolve().parents[1]
IDS = {f"SB-{number:02d}" for number in range(1, 65)}
OWNERS = {
    "architect", "build_vendor", "crypto_tls", "developer", "documentation",
    "dx_router", "ffi_edge", "http_protocol", "integrator", "maintainer",
    "quic_h3", "reviewer", "transport_io", "verification", "ws_protocol",
}
COLUMNS = ("ID", "Boundary", "Class", "Target", "Owner", "Required proof", "Status", "Review trigger")
POLICY_LINK = re.compile(r"\[(SB-\d+)\]\(docs/security_boundaries\.md#(sb-\d+)\)")
RESPONSE_SECTIONS = {"Supported versions", "Reporting a vulnerability", "Disclosure"}


def release_map(plan):
    section = plan.split("### 16.2 Boundary register and release map\n")[-1].split("\n### ")[0]
    expected = {}
    for line in section.splitlines():
        if "|" not in line or "SB-" not in line:
            continue
        cells = [cell.strip() for cell in line.split("|")[1:-1]]
        if len(cells) != 6 or cells[0] not in IDS or cells[0] in expected:
            raise ValueError(f"invalid or duplicate release map row: {line[:50]}")
        expected[cells[0]] = cells[2:5]
    if expected.keys() != IDS:
        raise ValueError("release map does not cover the approved IDs")
    return expected


def has_heading(path, anchor):
    if path.suffix != ".md" or not anchor:
        return False
    for heading in re.findall(r"^#+ (.+)$", path.read_text(), re.MULTILINE):
        slug = re.sub(r"[^\w -]", "", heading.lower()).replace(" ", "-")
        if slug == anchor:
            return True
    return False


def proof_files(identifier, proof):
    targets = re.findall(r"\[[^]]+\]\(([^)\s]+)\)", proof)
    if not targets or len(targets) != proof.count("]("):
        raise ValueError(f"{identifier}: missing or malformed local proof link")
    files = []
    for target in targets:
        name, separator, anchor = target.partition("#")
        path = (ROOT / "docs" / name).resolve()
        if not path.is_relative_to(ROOT) or not path.is_file() or not path.stat().st_size:
            raise ValueError(f"{identifier}: unavailable proof {target}")
        if separator and not has_heading(path, anchor):
            raise ValueError(f"{identifier}: missing proof section {target}")
        files.append(path.relative_to(ROOT).as_posix())
    return files


def validate_row(fields):
    identifier, boundary, kind, target, owners, proof, status, trigger = fields
    for column, value in zip(COLUMNS, fields):
        if value.lower() in {"", "-", "none", "n/a", "tbd", "pending", "later"}:
            raise ValueError(f"{identifier}: missing {column}")
    anchor = f'<a name="{identifier.lower()}"></a>'
    if not boundary.startswith(anchor) or not boundary[len(anchor):].strip():
        raise ValueError(f"{identifier}: missing anchor or boundary")
    if kind not in {"Fix", "Harden", "Accept", "Defer"}:
        raise ValueError(f"{identifier}: invalid class {kind}")
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", target):
        raise ValueError(f"{identifier}: expected target vMAJOR.MINOR.PATCH")
    for owner in owners.split(","):
        if owner.strip() not in OWNERS:
            raise ValueError(f"{identifier}: unknown owner {owner}")
    if status not in {"Open", "Closed", "Accept", "Defer"}:
        raise ValueError(f"{identifier}: invalid status {status}")
    if status in {"Accept", "Defer"}:
        review_date, _, trigger = trigger.partition(" ")
        try:
            date.fromisoformat(review_date)
        except ValueError:
            raise ValueError(f"{identifier}: review date required") from None
    if len(re.findall(r"[a-zA-Z]+", trigger)) < 2:
        raise ValueError(f"{identifier}: state the review condition")
    files = proof_files(identifier, proof)
    if status == "Accept" and (kind != "Accept" or not any(path.startswith("docs/adr/") for path in files)):
        raise ValueError(f"{identifier}: acceptance needs an ADR and Accept class")
    if status == "Closed":
        if kind not in {"Fix", "Harden"}:
            raise ValueError(f"{identifier}: only Fix or Harden can close")
        for prefix in ("docs/security/evidence/", ".github/workflows/", ("tests/", "scripts/")):
            if not any(path.startswith(prefix) for path in files):
                raise ValueError(f"{identifier}: closure needs evidence, a CI job and a test")


def validate(register, policy):
    expected = release_map((ROOT / "TODO.md").read_text())
    seen = set()
    in_table = False
    header = None
    for number, line in enumerate(register.splitlines(), 1):
        line = line.rstrip()
        if not line.startswith("|"):
            if "|" in line and "SB-" in line:
                raise ValueError(f"register line {number}: malformed row")
            in_table = False
            continue
        fields = [cell.strip() for cell in line.split("|")[1:-1]]
        if len(fields) != len(COLUMNS) or not line.endswith("|"):
            raise ValueError(f"register line {number}: expected {len(COLUMNS)} columns")
        if tuple(fields) == COLUMNS:
            header = number
            in_table = False
            continue
        if header == number - 1 and all(re.fullmatch(r":?-{3,}:?", field) for field in fields):
            in_table = True
            continue
        identifier = fields[0]
        if identifier not in IDS:
            raise ValueError(f"register line {number}: unknown ID {identifier}")
        if identifier in seen:
            raise ValueError(f"register line {number}: duplicate {identifier}")
        if not in_table:
            raise ValueError(f"{identifier}: row outside register table")
        validate_row(fields)
        if fields[2:5] != expected[identifier]:
            raise ValueError(f"{identifier}: class, target or owner differs from release map")
        seen.add(identifier)
    if seen != IDS:
        raise ValueError(f"register missing {', '.join(sorted(IDS - seen))}")
    validate_policy(policy)


def validate_policy(policy):
    # Headings can name an ID without repeating the paragraph's proof link.
    unknown = set(re.findall(r"\bSB-\w+", policy)) - IDS
    if unknown:
        raise ValueError(f"SECURITY.md: unknown IDs {', '.join(sorted(unknown))}")
    headings = set(re.findall(r"^## (.+)$", policy, re.MULTILINE))
    missing = (RESPONSE_SECTIONS | {"Security boundaries"}) - headings
    if missing:
        raise ValueError(f"SECURITY.md: missing {', '.join(sorted(missing))}")
    for section in re.split(r"(?m)^## ", policy)[1:]:
        heading = section.splitlines()[0]
        ids = {identifier for identifier, _ in POLICY_LINK.findall(section)}
        if not ids or (heading in RESPONSE_SECTIONS and "SB-05" not in ids):
            raise ValueError(f"SECURITY.md: unmapped section {heading}")
    # Blank lines delimit claims, including the support table and the intake list.
    for block in re.split(r"\n[ \t]*\n", policy.strip()):
        text = re.sub(r"^#+ .*$", "", block, flags=re.MULTILINE).strip()
        if not text:
            continue
        links = POLICY_LINK.findall(text)
        if not links or len(links) != len(re.findall(r"\bSB-\w+", text)):
            raise ValueError(f"SECURITY.md: missing or malformed boundary link near {text[:60]!r}")
        for identifier, anchor in links:
            if identifier.lower() != anchor:
                raise ValueError(f"SECURITY.md: invalid reference {identifier} -> {anchor}")


if __name__ == "__main__":
    try:
        validate((ROOT / "docs/security_boundaries.md").read_text(), (ROOT / "SECURITY.md").read_text())
    except (OSError, ValueError) as error:
        sys.exit(f"security boundaries: {error}")
    print(f"{len(IDS)} security boundaries and policy links verified")
