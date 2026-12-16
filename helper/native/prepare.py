"""Stage pinned Homebrew arm64_sequoia libraries without a system installation."""
import hashlib
import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.request

ROOT = Path(__file__).resolve().parent
CACHE = ROOT.parent / "vendor" / "bottles"
OUT = Path(sys.argv[1])
LIBS = {"libimobiledevice-1.0.6.dylib", "libimobiledevice-glue-1.0.0.dylib",
        "libplist-2.0.12.dylib", "libusbmuxd-2.0.7.dylib", "libssl.4.dylib", "libcrypto.4.dylib"}


def fetch(line):
    name, version, digest = line.split()
    archive = CACHE / digest
    if not archive.exists() or hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
        repo = "homebrew/core/" + name.replace("@", "/")
        for attempt in range(3):
            try:
                url = "https://ghcr.io/token?service=ghcr.io&scope=repository:" + repo + ":pull"
                with urllib.request.urlopen(url, timeout=20) as res:
                    token = json.load(res)["token"]
                req = urllib.request.Request(f"https://ghcr.io/v2/{repo}/blobs/sha256:{digest}")
                req.add_unredirected_header("Authorization", "Bearer " + token)
                with urllib.request.urlopen(req, timeout=60) as res:
                    data = res.read()
                break
            except OSError:
                if attempt == 2:
                    raise SystemExit(f"Cannot download {name} {version}") from None
                time.sleep(1)
        if hashlib.sha256(data).hexdigest() != digest:
            raise SystemExit(f"SHA-256 mismatch for {name} {version}")
        archive.write_bytes(data)
    return name, version, archive


def stage(name, version, archive):
    with tarfile.open(archive, "r:gz") as bottle:
        prefix = f"{name}/{version}/"
        for m in bottle:
            if not m.isfile() or not m.name.startswith(prefix):
                continue
            path = Path(m.name[len(prefix):])
            if path.is_absolute() or ".." in path.parts:
                raise ValueError("Invalid archive")
            if path.parent == Path("lib") and path.name in LIBS:
                target = OUT / "Frameworks" / path.name
            elif path.parts[0] == "include" and name in ("libimobiledevice", "libplist"):
                target = OUT / path
            elif path.name.startswith(("COPYING", "LICENSE", "AUTHORS")) and len(path.parts) == 1:
                target = OUT / "licenses" / name / path.name
            else:
                continue
            target.parent.mkdir(exist_ok=True, parents=True)
            with target.open("wb") as file:
                shutil.copyfileobj(bottle.extractfile(m), file)
    if not (OUT / "licenses" / name).is_dir():
        raise ValueError("Missing notices for " + name)


def relocate(lib):
    name = "@rpath/" + lib.name
    args = ["install_name_tool", "-id", name]
    lines = subprocess.check_output(["otool", "-L", str(lib)], text=True).splitlines()
    for line in lines[2:]:
        dep = line.strip().split(" (")[0]
        if dep.startswith(("/usr/lib/", "/System/Library/")):
            continue
        if Path(dep).name not in LIBS:
            raise ValueError("Unexpected shared library " + dep)
        args.extend(["-change", dep, "@loader_path/" + Path(dep).name])
    subprocess.run(args + [str(lib)], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", str(lib)], check=True)


CACHE.mkdir(exist_ok=True, parents=True)
with ThreadPoolExecutor(max_workers=5) as pool:
    for item in pool.map(fetch, (ROOT / "bottles.lock").read_text().splitlines()):
        stage(*item)
for filename in sorted(LIBS):
    relocate(OUT / "Frameworks" / filename)
