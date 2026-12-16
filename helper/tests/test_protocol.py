import asyncio
import io
import json
import pathlib
import sys
import unittest

HELPER = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(HELPER))

import iphone_link as link  # noqa: E402


def frame(kind, request_id, session_id=0, body=None, payload=b""):
    header = {
        "version": link.VERSION,
        "requestID": request_id,
        "sessionID": session_id,
        "kind": kind,
    }
    if body is not None:
        payload = json.dumps(body).encode("utf-8") + payload
    return header, payload


def encode(header, payload=b""):
    stream = io.BytesIO()
    link.write_frame(stream, header, payload)
    return stream.getvalue()


def decode_all(data):
    stream = io.BytesIO(data)
    result = []
    while True:
        item = link.read_frame(stream)
        if item is None:
            return result
        result.append(item)


class ProtocolTests(unittest.TestCase):
    def test_frame_roundtrip(self):
        data = encode(*frame("hello", 1, body={"version": 1}))
        decoded = decode_all(data)
        self.assertEqual(len(decoded), 1)
        header, payload = decoded[0]
        self.assertEqual(header["kind"], "hello")
        self.assertEqual(json.loads(payload), {"version": 1})

    def test_error_frame(self):
        header, payload = link.error_response(7, 4, "missing", "not found")
        self.assertEqual(header["kind"], "error")
        self.assertEqual(header["errorCode"], "missing")

    def test_path_validation(self):
        self.assertEqual(link.validate_components([]), [])
        self.assertEqual(link.validate_components(["100APPLE", "IMG_1.JPG"]), ["100APPLE", "IMG_1.JPG"])
        for bad in ([".."], ["."], [""], ["a/b"], ["a\\b"], ["a\x00b"]):
            with self.assertRaises(link.LinkError):
                link.validate_components(bad)

    def test_write_mode_is_rejected(self):
        backend = link.FakeBackend({"/DCIM/100APPLE/IMG_1.JPG": b"hello"})

        async def scenario():
            afc = await backend.open("serial")
            with self.assertRaises(link.LinkError):
                await afc.fopen("/DCIM/100APPLE/IMG_1.JPG", "w")

        asyncio.run(scenario())


class ServerTests(unittest.TestCase):
    def run_server(self, requests):
        data = b"".join(encode(*item) for item in requests)
        stdin = io.BytesIO(data)
        stdout = io.BytesIO()
        backend = link.FakeBackend({"/DCIM/100APPLE/IMG_1.JPG": b"hello world"})
        asyncio.run(link.serve(backend, stdin=stdin, stdout=stdout))
        return decode_all(stdout.getvalue())

    def test_handshake_devices_and_unknown_device(self):
        class ScriptedBackend(link.FakeBackend):
            pass

        backend = ScriptedBackend({"/DCIM/100APPLE/IMG_1.JPG": b"hello world"})
        server = link.Server(backend)

        async def scenario():
            hello, _ = await server.handle(*frame("hello", 1))
            self.assertEqual(hello["kind"], "hello")
            _, payload = await server.handle(*frame("devices", 2))
            devices = json.loads(payload)
            self.assertEqual(len(devices), 1)
            connected, payload = await server.handle(*frame("connect", 3, body={"temporaryID": devices[0]["temporaryID"]}))
            self.assertEqual(connected["kind"], "connect")
            session = json.loads(payload)["sessionID"]
            self.assertGreater(session, 0)
            unknown, payload = await server.handle(*frame("connect", 4, body={"temporaryID": "unknown"}))
            self.assertEqual(unknown["kind"], "error")
            self.assertEqual(unknown["errorCode"], "missing")

        asyncio.run(scenario())

    def test_refresh_replaces_names_and_preserves_in_flight_pages(self):
        class CountedAfc(link.FakeAfc):
            scans = 0

            async def listdir(self, path):
                self.scans += 1
                return await super().listdir(path)

        async def scenario():
            files = {f"/DCIM/{i:05}.JPG": b"x" for i in range(10_000)}
            afc = CountedAfc(files)
            server = link.Server(None, link.Session(afc=afc, session_id=1))

            async def page(cursor=None, folder=None):
                _, data = await server.list_directory(1, 1, {"components": folder or [], "cursor": cursor})
                return json.loads(data)

            old = await page()
            for i in range(10):
                del files[f"/DCIM/{i:05}.JPG"]
            current = await page()
            self.assertEqual(current["entries"][0]["name"], "00010.JPG")
            with self.assertRaises(link.LinkError):
                await page(old["cursor"], ["other"])
            del files["/DCIM/00500.JPG"]
            continued = await page(old["cursor"])
            self.assertEqual(continued["entries"][0]["name"], "00500.JPG")
            self.assertIsNone(continued["entries"][0]["size"])
            with self.assertRaises(link.LinkError):
                await page(old["cursor"])
            names = []
            while True:
                names.extend(entry["name"] for entry in current["entries"])
                if current["done"]:
                    break
                current = await page(current["cursor"])
            self.assertEqual(names, [f"{i:05}.JPG" for i in range(10, 10_000)])
            self.assertEqual(afc.scans, 2)
            self.assertEqual(len(server.session.list_cache), 1)
            await server.session.close()
            self.assertFalse(server.session.list_cache)

        asyncio.run(scenario())

    def test_unsupported_pread_seeks_on_separate_handle_only(self):
        class SeekAfc(link.FakeAfc):
            calls = 0
            status = 15
            wrong_position = False

            async def pread(self, identifier, limit, offset):
                self.calls += 1
                error = OSError()
                error.status = self.status
                raise error

            async def fseek(self, identifier, offset):
                self.handles[identifier].seek(offset)

            async def ftell(self, identifier):
                return self.handles[identifier].tell() + int(self.wrong_position)

        async def scenario():
            path = "/DCIM/test.MOV"
            afc = SeekAfc({path: b"abcdefghij"})
            main = await afc.fopen(path, "r")
            handle = link.Handle(afc, "r", main, 10, path)
            self.assertEqual(await handle.read_at(6, 3), b"ghi")
            self.assertEqual(await handle.read_at(2, 1), b"c")
            self.assertEqual(afc.calls, 1)
            self.assertEqual(await afc.fread(main, 1), b"a")
            afc.wrong_position = True
            with self.assertRaises(link.LinkError):
                await handle.read_at(2, 1)
            self.assertEqual(list(afc.handles), [main])
            afc.status = None
            with self.assertRaises(OSError):
                await link.Handle(afc, "r", main, 10, path).read_at(2, 1)
            self.assertEqual(list(afc.handles), [main])

        asyncio.run(scenario())

    def test_full_read_cycle_with_one_process(self):
        class ScriptedBackend(link.FakeBackend):
            pass

        backend = ScriptedBackend({"/DCIM/100APPLE/IMG_1.JPG": b"hello world"})
        server = link.Server(backend)

        async def scenario():
            hello, _ = await server.handle(*frame("hello", 1))
            devices, payload = await server.handle(*frame("devices", 2))
            temporary = json.loads(payload)[0]["temporaryID"]
            connected, payload = await server.handle(*frame("connect", 3, body={"temporaryID": temporary}))
            session = json.loads(payload)["sessionID"]
            listing, payload = await server.handle(*frame("list", 4, session, {"components": ["100APPLE"]}))
            entries = json.loads(payload)["entries"]
            self.assertEqual(entries[0]["name"], "IMG_1.JPG")
            self.assertEqual(entries[0]["size"], 11)
            opened, payload = await server.handle(*frame("open", 5, session, {"components": ["100APPLE", "IMG_1.JPG"]}))
            handle = json.loads(payload)["handle"]
            read, payload = await server.handle(*frame("read", 6, session, {"handle": handle, "limit": 5}))
            self.assertEqual(payload, b"hello")
            self.assertEqual(json.loads(read["message"])["offset"], 0)
            read_at, payload = await server.handle(*frame("readAt", 7, session, {"handle": handle, "offset": 6, "limit": 5}))
            self.assertEqual(payload, b"world")
            hashed, _ = await server.handle(*frame("hashRange", 8, session, {
                "components": ["100APPLE", "IMG_1.JPG"], "offset": 0, "length": 5
            }))
            self.assertEqual(hashed["kind"], "error")
            self.assertEqual(hashed["errorCode"], "unsupported")
            closed, _ = await server.handle(*frame("close", 9, session, {"handle": handle}))
            self.assertEqual(closed["kind"], "close")
            disconnected, _ = await server.handle(*frame("disconnect", 10, session))
            self.assertEqual(disconnected["kind"], "disconnect")

        asyncio.run(scenario())

    def test_invalid_path_is_rejected_by_server(self):
        backend = link.FakeBackend({"/DCIM/100APPLE/IMG_1.JPG": b"x"})
        server = link.Server(backend)

        async def scenario():
            _, payload = await server.handle(*frame("devices", 1))
            temporary = json.loads(payload)[0]["temporaryID"]
            _, payload = await server.handle(*frame("connect", 2, body={"temporaryID": temporary}))
            session = json.loads(payload)["sessionID"]
            header, payload = await server.handle(*frame("stat", 3, session, {"components": ["..", "etc"]}))
            self.assertEqual(header["kind"], "error")
            self.assertIn(header["errorCode"], {"readFailed", "missing"})

        asyncio.run(scenario())

    def test_two_sessions_do_not_share_handles(self):
        backend = link.FakeBackend({"/DCIM/100APPLE/IMG_1.JPG": b"hello"})
        server = link.Server(backend)

        async def scenario():
            _, payload = await server.handle(*frame("devices", 1))
            temporary = json.loads(payload)[0]["temporaryID"]
            _, payload = await server.handle(*frame("connect", 2, body={"temporaryID": temporary}))
            first_session = json.loads(payload)["sessionID"]
            _, payload = await server.handle(*frame("connect", 3, body={"temporaryID": temporary}))
            second_session = json.loads(payload)["sessionID"]
            self.assertNotEqual(first_session, second_session)
            header, _ = await server.handle(*frame("open", 4, first_session, {
                "components": ["100APPLE", "IMG_1.JPG"]
            }))
            self.assertEqual(header["kind"], "error")
            self.assertEqual(header["errorCode"], "disconnected")

        asyncio.run(scenario())

    def test_background_measurement_reuses_probe_and_yields_between_pages(self):
        class CountedAfc(link.FakeAfc):
            scans = 0

            async def listdir(self, path):
                self.scans += 1
                return await super().listdir(path)

        async def scenario():
            afc = CountedAfc({f"/DCIM/{i}.jpg": b"xx" for i in range(75)})
            server = link.Server(None, link.Session(afc=afc, session_id=1))
            _, data = await server.probe_directory(1, 1, {"components": [], "prepareList": True})
            cursor = json.loads(data)["cursor"]
            sizes = []
            while cursor:
                _, data = await server.list_directory(2, 1, {
                    "components": [], "cursor": cursor, "background": True
                })
                page = json.loads(data)
                sizes.append([item["size"] for item in page["entries"]])
                cursor = page["cursor"]
            self.assertEqual(list(map(len, sizes)), [32, 32, 11])
            self.assertEqual(sum(map(sum, sizes)), 150)
            self.assertEqual(afc.scans, 1)
            self.assertFalse(server.session.list_cache)
            self.assertFalse(afc.handles)

        asyncio.run(scenario())

    def test_wal_absence_is_distinct_from_failed_stat_and_unknown_metadata(self):
        class MetadataAfc:
            failure = None

            async def stat(self, path):
                if self.failure:
                    raise self.failure
                return {}

        async def scenario():
            afc = MetadataAfc()
            server = link.Server(None, link.Session(afc=afc, session_id=1))
            request = frame("statMetadata", 1, 1, {"kind": "wal"})
            header, data = await server.handle(*request)
            self.assertEqual(header["kind"], "statMetadata")
            self.assertIsNone(json.loads(data)["size"])
            self.assertIsNone(json.loads(data)["modified"])
            for error, code in [(FileNotFoundError(), "missing"), (PermissionError(), "denied"),
                                (ConnectionError(), "disconnected"), (OSError(), "readFailed"),
                                (RuntimeError("missing response"), "readFailed")]:
                afc.failure = error
                header, _ = await server.handle(*request)
                self.assertEqual(header["errorCode"], code)

        asyncio.run(scenario())

    def test_probe_reports_empty_and_non_empty_folder(self):
        backend = link.FakeBackend({"/DCIM/100APPLE/IMG_1.JPG": b"x"})
        server = link.Server(backend)

        async def scenario():
            _, payload = await server.handle(*frame("devices", 1))
            temporary = json.loads(payload)[0]["temporaryID"]
            _, payload = await server.handle(*frame("connect", 2, body={"temporaryID": temporary}))
            session = json.loads(payload)["sessionID"]
            header, payload = await server.handle(*frame("probe", 3, session, {"components": ["100APPLE"]}))
            self.assertEqual(header["kind"], "probe")
            self.assertTrue(json.loads(payload)["hasEntries"])
            header, payload = await server.handle(*frame("probe", 4, session, {"components": ["101APPLE"]}))
            self.assertEqual(header["kind"], "probe")
            self.assertFalse(json.loads(payload)["hasEntries"])

        asyncio.run(scenario())



if __name__ == "__main__":
    unittest.main()
