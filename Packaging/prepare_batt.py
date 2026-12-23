#!/usr/bin/env python3
"""Prepare an unmodified batt release and its source for offline packaging."""
import base64
import hashlib
import io
import json
import os
import re
import subprocess
import tarfile
import tempfile
import zipfile
from pathlib import Path

OUT = Path(__file__).resolve().parents[1] / ".build" / "batt-input"
TAG = "v0.10.0"
REV = "f92b26475274a0261eab536737a51177041aaf50"
RELEASE = f"batt-{TAG}-darwin-arm64.tar.gz"
SOURCE = f"batt-{REV}.tar.gz"
RELEASE_SHA = "fe4e3900c3388278c3af0892ae17dae12f800667bad24ce538ffda2e811f0d8f"
SOURCE_SHA = "05d118f2db96df02f5deba40416408ff7eb52c860d81165dce08d55f265c0bf2"

NOTES = f"""batt {TAG} · https://github.com/charlie0129/batt
Revision {REV}
Upstream release {RELEASE}
SHA-256 {RELEASE_SHA}
Source archive {SOURCE}
SHA-256 {SOURCE_SHA}

The original LICENSE and upstream build scripts are in the source tarball.
The proxy directory contains the source archives for the modules required
by go.mod. Their file contents were checked against the upstream go.sum.
The licenses directory collects copies of their individual licenses.

To rebuild offline on Apple Silicon, install Go (1.24.5 or newer) and
the macOS Command Line Tools. Unzip this archive into a writable directory
with no spaces in its path, open Terminal there and run

tar -xzf {SOURCE}
export GOPROXY="file://$PWD/proxy"
export GOTOOLCHAIN=local GOWORK=off
cd batt-{REV}
make build VERSION={TAG} GIT_COMMIT={REV} GOOS=darwin GOARCH=arm64

The executable is bin/batt. Toolchain versions can affect the binary.
"""


def write(path, data, mode=0o644):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        tmp.write(data)
        os.fchmod(tmp.fileno(), mode)
    os.replace(tmp.name, path)


def fetch(key, url, verify):
    """Recheck cached inputs on every run. Never cache an unverified download."""
    path = OUT / "cache" / key
    if path.is_file():
        data = path.read_bytes()
    else:
        data = subprocess.check_output([
            "/usr/bin/curl", "-q", "-fsSL", "--proto", "=https",
            "--max-time", "90", "--retry", "2", url,
        ])
    if not verify(data):
        raise ValueError(f"Checksum mismatch for {key}. Check the cache before retrying.")
    if not path.is_file():
        write(path, data)
    return data


def tar_bytes(data, name):
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        member = archive.getmember(name)
        if not member.isfile():
            raise ValueError(f"Expected a regular file for {name}")
        return archive.extractfile(member).read()


def go_hash(files):
    """Go dirhash.Hash1 over sorted filenames and their file hashes."""
    digest = hashlib.sha256()
    for name in sorted(files):
        digest.update(f"{hashlib.sha256(files[name]).hexdigest()}  {name}\n".encode())
    return "h1:" + base64.b64encode(digest.digest()).decode()


def checked_module(data, prefix, checksum):
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        names = z.namelist()
        if len(names) != len(set(names)) or any(
            not name.startswith(prefix) or ".." in name.split("/") or "\\" in name
            for name in names
        ):
            return False
        return go_hash({name: z.read(name) for name in names}) == checksum


def proxy_files(go_mod, go_sum):
    sums = {(m, v): h for m, v, h in (line.split() for line in go_sum.splitlines())}
    # All names in this pinned go.mod are lowercase and need no proxy escaping.
    modules = re.findall(r"^\s+([a-z0-9./_-]+) (v[0-9a-z.-]+)", go_mod, re.MULTILINE)
    if set(modules) != {(m, v) for m, v in sums if "/" not in v}:
        raise ValueError("Unexpected dependency list in batt source")
    for module, version in modules:
        key = f"{module}/@v/{version}"
        prefix = f"{module}@{version}/"
        data = fetch(key + ".zip", f"https://proxy.golang.org/{key}.zip",
                     lambda b: checked_module(b, prefix, sums[module, version]))
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            # Older packages such as pkg/errors use a generated go.mod.
            mod = (z.read(prefix + "go.mod") if prefix + "go.mod" in z.namelist()
                   else f"module {module}\n".encode())
            if go_hash({"go.mod": mod}) != sums[module, version + "/go.mod"]:
                raise ValueError(f"Invalid go.mod for {module}")
            license_name = next(n for n in z.namelist() if n.startswith(prefix + "LICENSE"))
            yield "licenses/" + license_name, z.read(license_name)
        yield "proxy/" + key + ".zip", data
        yield "proxy/" + key + ".mod", mod
        yield "proxy/" + key + ".info", json.dumps({"Version": version}).encode()


def main():
    release = fetch(RELEASE, f"https://github.com/charlie0129/batt/releases/download/{TAG}/{RELEASE}",
                    lambda b: hashlib.sha256(b).hexdigest() == RELEASE_SHA)
    source = fetch(SOURCE, f"https://codeload.github.com/charlie0129/batt/tar.gz/{REV}",
                   lambda b: hashlib.sha256(b).hexdigest() == SOURCE_SHA)
    license_text = tar_bytes(release, "LICENSE")
    if license_text != tar_bytes(source, f"batt-{REV}/LICENSE"):
        raise ValueError("Release and source licenses differ")
    go_mod = tar_bytes(source, f"batt-{REV}/go.mod").decode()
    go_sum = tar_bytes(source, f"batt-{REV}/go.sum").decode()
    contents = {"BUILD.txt": NOTES.encode(), "LICENSE": license_text, SOURCE: source}
    contents.update(proxy_files(go_mod, go_sum))
    result = io.BytesIO()
    with zipfile.ZipFile(result, "w") as z:
        for name, data in sorted(contents.items()):
            # Fixed timestamps, no system metadata or developer paths.
            entry = zipfile.ZipInfo(name)
            entry.external_attr = 0o100644 << 16
            z.writestr(entry, data)
    write(OUT / "batt-source.zip", result.getvalue())
    write(OUT / "LICENSE", license_text)
    write(OUT / "batt", tar_bytes(release, "batt"), 0o755)
    print(f"Verified batt {TAG} for macOS arm64 and corresponding source.")


if __name__ == "__main__":
    main()
