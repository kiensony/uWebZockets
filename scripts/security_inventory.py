"""Generate or verify the source SBOM using only the checkout and Git index."""

from base64 import b64decode
from hashlib import sha256
import json
from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
BOM = ROOT / "docs/security/sbom.json"
LICENSES = {
    "boringssl": "Apache-2.0",
    "libdeflate": "MIT",
    "libxev": "MIT",
    "lshpack": "MIT",
    "lsqpack": "MIT",
    "lsquic": "MIT AND BSD-3-Clause",
    "tachyon": "MIT",
    "zlib": "Zlib",
    "zslay": "MIT",
}
DIRECT = LICENSES.keys() - {"zslay"}
# Bundled code is pinned by its containing source tree.
BUNDLED = {
    "boringssl": {
        "fiat-crypto": ("third_party/fiat", "Apache-2.0"),
    },
    "lshpack": {
        "musl-queue": ("compat/queue/sys/queue.h", "BSD-3-Clause"),
    },
    "lsquic": {
        "minmax": ("src/liblsquic/lsquic_minmax.c", "BSD-3-Clause"),
        "rapidhash": ("src/liblsquic/lsquic_rapidhash.h", "BSD-2-Clause"),
        "windows-queue": ("wincompat/sys/queue.h", "BSD-3-Clause"),
        "xxhash": ("src/liblsquic/lsquic_xxhash.c", "BSD-2-Clause"),
    },
}


def match(pattern, text, description):
    found = re.findall(pattern, text, re.MULTILINE)
    if len(found) != 1:
        raise ValueError(f"expected one {description}")
    return found[0]


def verify_views(zon, urls, nix, pins):
    # Check each name, URL and hash together. Reordering whole entries is harmless.
    names = [pin["name"] for pin in pins.values()]
    if sorted(names) != sorted(LICENSES):
        raise ValueError("package set changed, review the licenses and dependency graph")
    if sorted(pin["url"] for pin in pins.values()) != urls.splitlines():
        raise ValueError("build.zig.zon.txt differs from the JSON sources")
    # Reject unparsed entries too, including a new local path outside the SBOM.
    dependencies = match(r"(?s)^    \.dependencies = \.\{\n(.*?)^    \},$", zon, "Zig dependency table")
    dependencies = re.sub(r"^\s*//.*$", "", dependencies, flags=re.MULTILINE)
    entry = re.compile(r'\.(\w+) = \.\{\s*\.url = "([^"]+)",\s*\.hash = "([^"]+)",\s*\},')
    expected = sorted((pin["name"], pin["url"], key) for key, pin in pins.items() if pin["name"] in DIRECT)
    if sorted(entry.findall(dependencies)) != expected or entry.sub("", dependencies).strip():
        raise ValueError("build.zig.zon differs from the direct JSON sources")
    table = match(r"(?s)^  packages = \{\n(.*?)^  \};$", nix, "Nix package table")
    package_entry = re.compile(r'^    "([^"]+)" = (fetchZigGit|fetchzip) \{([^}]+)\};', re.MULTILINE)
    packages = package_entry.findall(table)
    if sorted(key for key, _, _ in packages) != sorted(pins) or package_entry.sub("", table).strip():
        raise ValueError("build.zig.zon.nix package set differs from JSON")
    hashes = {}
    for key, fetch, body in packages:
        pin = pins[key]
        attrs = dict(re.findall(r'(\w+) = "([^"]+)";', body))
        url = attrs["url"]
        if fetch == "fetchZigGit":
            url = f"git+{url}#{attrs['rev']}"
            if not re.fullmatch(r"[a-f0-9]{40}", attrs["rev"]):
                raise ValueError(f"expected full revision for {pin['name']}")
        if url != pin["url"] or attrs["name"] != pin["name"]:
            raise ValueError(f"Nix source mismatch for {pin['name']}")
        for digest in (pin["hash"], attrs["hash"]):
            if not re.fullmatch(r"sha256-[A-Za-z0-9+/]{43}=", digest):
                raise ValueError(f"invalid SHA-256 for {pin['name']}")
        # zlib has a compressed release digest in JSON and a fetchzip tree digest in Nix.
        if pin["name"] != "zlib" and pin["hash"] != attrs["hash"]:
            raise ValueError(f"Nix hash mismatch for {pin['name']}")
        hashes[key] = attrs["hash"]
    return hashes


def package(key, pin, nix_hash):
    name = pin["name"]
    source = pin["url"]
    vcs = source.startswith("git+")
    version = source.split("#")[1] if vcs else match(r"/v([0-9.]+)(?:/|\.tar\.gz)", source, name)
    spec = LICENSES[name]
    license_entry = {"expression": spec} if " AND " in spec else {"license": {"id": spec}}
    reference = {"type": "vcs" if vcs else "distribution", "url": source}
    if name == "zlib":
        digest = b64decode(pin["hash"].removeprefix("sha256-"), validate=True).hex()
        reference["hashes"] = [{"alg": "SHA-256", "content": digest}]
    return {
        "type": "library", "bom-ref": name, "name": name, "version": version,
        "scope": "required", "licenses": [license_entry], "externalReferences": [reference],
        "properties": [
            {"name": "uwz:zig:package", "value": key},
            {"name": "uwz:zon2nix:hash", "value": pin["hash"]},
            {"name": "uwz:nix:hash", "value": nix_hash},
        ],
    }


def sqlite():
    root = ROOT / "vendor/sqlite"
    source = (root / "provenance.md").read_text()
    archive = match(r"^Source archive: <([^>]+)>", source, "SQLite URL")
    digest = match(r"^([0-9a-f]{64})$", source, "SQLite archive hash")
    properties = []
    for file in ("sqlite3.c", "sqlite3.h"):
        value = sha256((root / file).read_bytes()).hexdigest()
        if f"{value}  {file}" not in source.splitlines():
            raise ValueError(f"SQLite provenance mismatch for {file}")
        properties.append({"name": f"uwz:{file}:sha256", "value": value})
    return {
        "type": "library", "bom-ref": "sqlite", "name": "sqlite", "scope": "optional",
        "version": match(r"^# SQLite ([0-9.]+)$", source, "SQLite version"),
        "licenses": [{"license": {"name": "Public domain"}}],
        "externalReferences": [{
            "type": "distribution", "url": archive,
            "hashes": [{"alg": "SHA3-256", "content": digest}],
        }],
        "properties": properties,
    }


def h1spec():
    entry = subprocess.check_output(["git", "ls-files", "-s", "vendor/h1spec"], cwd=ROOT, text=True)
    revision = match(r"^160000 ([0-9a-f]{40}) 0\tvendor/h1spec$", entry, "h1spec gitlink")
    url = match(r"^\s*url = (https://github.com/farbenbuilds/h1spec)$",
                (ROOT / ".gitmodules").read_text(), "h1spec fork URL")
    return {
        "type": "application", "bom-ref": "h1spec", "name": "h1spec",
        "version": revision, "scope": "excluded",
        "externalReferences": [{"type": "vcs", "url": url}],
        "properties": [{"name": "uwz:license:status", "value": "Unverified, test only. Exclude from distribution."}],
    }


def unicode_tables():
    table = "src/sql/unicode_3_2.zig"
    return {
        "type": "data", "bom-ref": "unicode", "name": "unicode", "version": "3.2",
        "scope": "optional", "licenses": [{"license": {"id": "Unicode-3.0"}}],
        "hashes": [{"alg": "SHA-256", "content": sha256((ROOT / table).read_bytes()).hexdigest()}],
        "properties": [{"name": "uwz:source", "value": table}],
    }


def inventory():
    zon = (ROOT / "build.zig.zon").read_text()
    pins = json.loads((ROOT / "build.zig.zon.json").read_text())
    hashes = verify_views(zon, (ROOT / "build.zig.zon.txt").read_text(),
                          (ROOT / "build.zig.zon.nix").read_text(), pins)
    packages = [h1spec(), sqlite(), unicode_tables()]
    graph = {
        "uWebZockets": sorted(DIRECT | {"sqlite", "unicode"}),
        "lsquic": ["boringssl", "lshpack", "lsqpack", "zlib"],
        "tachyon": ["zslay"],
    }
    for key, pin in pins.items():
        parent = package(key, pin, hashes[key])
        packages.append(parent)
        source = parent["name"]
        for name, (path, identifier) in BUNDLED.get(source, {}).items():
            graph.setdefault(source, []).append(name)
            packages.append({
                "type": "file" if path.endswith((".h", ".c")) else "library",
                "bom-ref": name, "name": name, "version": parent["version"],
                "scope": "optional" if name.endswith("-queue") else "required",
                "licenses": [{"license": {"id": identifier}}],
                "properties": [{"name": "uwz:source", "value": f"{source}/{path}"}],
            })
    packages.sort(key=lambda item: item["name"])
    project = {
        "type": "library", "bom-ref": "uWebZockets", "name": "uWebZockets",
        "version": match(r'^\s*\.version = "([0-9.]+)",$', zon, "package version"),
        "licenses": [{"license": {"id": "MIT"}}],
    }
    return {
        "bomFormat": "CycloneDX", "specVersion": "1.6", "version": 1,
        "metadata": {"component": project}, "components": packages,
        "dependencies": [{"ref": item["bom-ref"], "dependsOn": graph.get(item["bom-ref"], [])}
                         for item in [project, *packages]],
    }


def main():
    if sys.argv[1:] not in (["--write"], ["--check"]):
        sys.exit("usage: security_inventory.py --write | --check")
    data = (json.dumps(inventory(), indent=2) + "\n").encode()
    if sys.argv[1] == "--write":
        BOM.parent.mkdir(parents=True, exist_ok=True)
        BOM.write_bytes(data)
    elif data != BOM.read_bytes():
        sys.exit("stale docs/security/sbom.json, review inputs and run python3 scripts/security_inventory.py --write")
    print("security inventory: four dependency views and source SBOM agree")


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"security inventory: {error}")
