"""Probe the archived binary without contacting a phone or reading the keychain."""
import json
from pathlib import Path
import struct
import subprocess
import sys

app = Path(sys.argv[1]).resolve() / "Contents"
helper = app / "MacOS/PhotoLink"
libraries = list((app / "Frameworks").glob("*.dylib"))
assert len(libraries) == 6
for file in [helper, *libraries]:
    deps = subprocess.check_output(["otool", "-L", str(file)], text=True).splitlines()[1:]
    for dep in deps:
        assert dep.strip().startswith(("@loader_path/", "@rpath/", "/usr/lib/", "/System/Library/")), dep
assert not any("python" in p.name.lower() for p in app.rglob("*"))
header = json.dumps(dict(version=1, sessionID=0, requestID=1, kind="hello", byteCount=0)).encode()
reply = subprocess.run([helper], input=struct.pack(">I", len(header)) + header,
                       stdout=subprocess.PIPE, timeout=10, check=True, env={}).stdout
length, = struct.unpack(">I", reply[:4])
assert json.loads(reply[4:4+length])["kind"] == "hello"
assert json.loads(reply[4+length:]) == {"version": 1, "capabilities": ["readAt", "hashRange"]}
