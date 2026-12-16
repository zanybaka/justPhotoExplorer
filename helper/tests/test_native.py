"""Drive the shipping Swift server through protocol v1 and an independent AFC packet peer."""
import datetime
import hashlib
import json
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[2]
HEADER = struct.Struct("<8sQQQQ")
WORD = struct.Struct("<Q")
FILE = b"hello world"
STAMP = 1765432100123456598
BIG = 5 * 1024**3


@unittest.skipUnless(sys.platform == "darwin", "Native macOS helper")
class NativeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.binary = Path(tmp.name) / "PhotoLinkTest"
        subprocess.run(["swiftc", "Sources/PhotoExplorerLink/LinkProtocol.swift",
                        "helper/native/AFC.swift", "helper/native/Server.swift",
                        "helper/native/main.swift", "helper/tests/FixtureUSB.swift",
                        "-o", str(cls.binary)], cwd=ROOT, check=True)

    def setUp(self):
        self.ops = []
        self.failure = None
        self.fallback = False
        self.broken = False
        self.out_of_order = False
        self.wal_status = 8
        self.session = 0
        self.next_id = 0
        self.peer, child = socket.socketpair()
        self.peer.settimeout(5)
        self.process = subprocess.Popen([self.binary], stdin=-1, stdout=-1, stderr=child)
        child.close()
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()
        self.addCleanup(self.finish)
        self.assertIn("readAt", self.call("hello")["capabilities"])
        self.device = self.call("devices")[0]["temporaryID"]
        self.connect()

    def connect(self):
        result = self.call("connect", temporaryID=self.device)
        self.assertEqual(result["stableID"], "synthetic")
        self.session = result["sessionID"]

    def finish(self):
        self.process.stdin.close()
        try:
            self.process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        self.process.stdout.close()
        self.thread.join(timeout=3)
        self.peer.close()
        if self.failure:
            raise self.failure
        self.assertEqual(self.process.returncode, 0)
        self.assertFalse(self.thread.is_alive())

    def call(self, operation, expected=None, **body):
        self.next_id += 1
        data = json.dumps(body).encode()
        header = json.dumps(dict(kind=operation, version=1, sessionID=self.session,
                                 requestID=self.next_id, byteCount=len(data))).encode()
        self.process.stdin.write(struct.pack(">I", len(header)) + header + data)
        self.process.stdin.flush()
        out = self.process.stdout
        size, = struct.unpack(">I", out.read(4))
        h = json.loads(out.read(size))
        payload = out.read(h["byteCount"])
        self.assertEqual((h["sessionID"], h["requestID"]), (self.session, self.next_id))
        self.assertEqual(h.get("errorCode"), expected)
        if expected:
            return
        if operation in ("read", "readAt", "hashRange"):
            return payload
        return json.loads(payload)

    def serve(self):
        try:
            with self.peer.makefile("rb") as stream:
                positions = {}
                batch = []
                while True:
                    raw = stream.read(40)
                    if not raw:
                        break
                    magic, length, first, seq, op = HEADER.unpack(raw)
                    self.assertEqual((magic, first), (b"CFA6LPAA", length))
                    args = stream.read(length - 40)
                    self.ops.append(op)
                    kind, data = self.answer(op, args, positions)
                    size = 40 + len(data)
                    packet = HEADER.pack(magic, size, size, seq, kind) + data
                    if self.out_of_order and op == 10:
                        batch.append(packet)
                        if len(batch) == 4:
                            self.peer.sendall(b"".join(reversed(batch)))
                            batch.clear()
                    else:
                        self.peer.sendall(packet)
        except Exception as exc:
            self.failure = exc
            self.peer.close()

    def answer(self, op, args, positions):
        if op == 3:
            self.assertEqual(args, b"/DCIM\0")
            return 2, b".\0..\0" + b"".join(f"{i:05}.jpg\0".encode() for i in range(9991))
        if op == 10:
            if args == b"/DCIM/link\0":
                return 2, b"st_ifmt\0S_IFLNK\0"
            if args == b"/PhotoData/Photos.sqlite-wal\0":
                return 1, WORD.pack(self.wal_status)
            size = BIG if args == b"/DCIM/movie.mov\0" else len(FILE)
            if self.out_of_order:
                size = int(args[6:11])
            return 2, (b"st_ifmt\0S_IFREG\0st_size\0" + str(size).encode() +
                       b"\0st_mtime\0" + str(STAMP).encode() + b"\0")
        if op == 13:
            self.assertEqual(WORD.unpack_from(args)[0], 1)
            self.assertIn(args[8:], [b"/DCIM/file.jpg\0", b"/PhotoData/Photos.sqlite\0",
                                     b"/DCIM/movie.mov\0"])
            handle = len(positions) + 1
            positions[handle] = 0
            return 14, WORD.pack(handle)
        if op == 31:
            start, length = struct.unpack_from("<QQ", args)
            self.assertEqual(args[16:], b"/DCIM/file.jpg\0")
            return 2, hashlib.sha1(FILE[start:start+length]).digest()
        handle, = WORD.unpack_from(args)
        if op == 39:
            _, length, offset = struct.unpack("<QQQ", args)
            if self.broken:
                return 1, WORD.pack(11)
            if self.fallback:
                return 1, WORD.pack(15)
            if offset == BIG - 3:
                return 2, b"end"
            return 2, FILE[offset:offset+length]
        if op == 15:
            _, length = struct.unpack("<QQ", args)
            start = positions[handle]
            positions[handle] += length
            return 2, FILE[start:start+length]
        if op == 17:
            _, whence, positions[handle] = struct.unpack("<QQQ", args)
            self.assertEqual(whence, 0)
        elif op == 18:
            return 19, WORD.pack(positions[handle])
        elif op == 20:
            del positions[handle]
        else:
            self.fail(f"Unexpected operation {op}")
        return 1, WORD.pack(0)

    def test_reconcile_one_listing_no_per_file_stats(self):
        cursor = self.call("probe", components=[], prepareList=True)["cursor"]
        names = []
        while cursor:
            page = self.call("list", components=[], cursor=cursor, namesOnly=True)
            names.extend(page["names"])
            self.assertLessEqual(len(page["names"]), 500)
            cursor = page.get("cursor")
        self.assertEqual(len(set(names)), 9991)
        self.assertEqual(self.ops, [3])
        self.call("stat", components=["new.jpg"])
        self.assertEqual(self.ops, [3, 10])

    def test_pages_paths_and_stale_cursor(self):
        cursor = self.call("probe", components=[], prepareList=True)["cursor"]
        self.call("list", "readFailed", components=["other"], cursor=cursor)
        page = self.call("list", components=[], cursor=cursor, background=True)
        self.assertEqual(len(page["entries"]), 32)
        self.call("list", "readFailed", components=[], cursor=cursor)
        for part in ("", "..", ".", "/etc", "a\\b", "a\0b"):
            self.call("open", "readFailed", components=[part])
        self.call("openMetadata", "unsupported", kind="other")
        self.assertEqual(self.ops, [3] + [10] * 32)
        self.call("open", "denied", components=["link"])
        self.assertNotIn(13, self.ops)

    def test_four_stats_are_pipelined_and_reordered_by_packet_id(self):
        self.out_of_order = True
        result = self.call("list", components=[], background=True)
        self.assertEqual([entry["size"] for entry in result["entries"]], list(range(32)))
        self.assertEqual(self.ops, [3] + [10] * 32)

    def test_metadata_and_catalog_time(self):
        stamp = datetime.datetime.fromtimestamp(STAMP / 10**9).timestamp()
        self.assertEqual(self.call("stat", components=["file.jpg"])["modified"], stamp)
        self.call("statMetadata", "missing", kind="wal")
        self.wal_status = 10
        self.call("statMetadata", "denied", kind="wal")
        self.wal_status = 20
        self.call("statMetadata", "readFailed", kind="wal")
        self.assertEqual(self.call("statMetadata", kind="main")["type"], "sqlite")
        self.call("openMetadata", kind="main")

    def test_read_hash_and_large_offsets(self):
        h = self.call("open", components=["movie.mov"])["handle"]
        self.assertEqual(self.call("readAt", handle=h, offset=BIG-3, limit=10), b"end")
        self.call("readAt", "readFailed", handle=h, offset=BIG+1, limit=1)
        self.call("read", "readFailed", handle=h, limit=1048577)
        self.call("close", handle=h)
        digest = self.call("hashRange", components=["file.jpg"], offset=1, length=4)
        self.assertEqual(digest, hashlib.sha1(FILE[1:5]).digest())
        self.assertEqual(self.ops, [10, 13, 39, 20, 31])

    def test_pread_fallback_only_for_unsupported(self):
        self.fallback = True
        h = self.call("open", components=["file.jpg"])["handle"]
        self.assertEqual(self.call("read", handle=h, limit=5), b"hello")
        self.assertEqual(self.call("readAt", handle=h, offset=6, limit=4), b"worl")
        self.assertEqual(self.call("read", handle=h, limit=6), b" world")
        self.assertEqual(self.ops, [10, 13, 15, 39, 13, 17, 18, 15, 20, 15])

    def test_disconnect_invalidates_handles_and_never_retries(self):
        h = self.call("open", components=["file.jpg"])["handle"]
        self.broken = True
        self.call("readAt", "disconnected", handle=h, offset=2, limit=2)
        self.call("read", "disconnected", handle=h, limit=2)
        self.assertEqual(self.ops, [10, 13, 39])
        previous = self.session
        self.connect()
        self.call("read", "readFailed", handle=h, limit=2)
        current, self.session = self.session, previous
        self.call("disconnect", "disconnected")
        self.session = current
        self.call("stat", components=["file.jpg"])
