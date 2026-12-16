#!/usr/bin/env python3
"""Запускает программу связи с имитатором телефона для интеграционных тестов."""
import asyncio
import json
import pathlib
import sys

HELPER = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(HELPER))

import iphone_link as link  # noqa: E402

FILES = {
    "/DCIM/100APPLE/IMG_1.JPG": b"hello world",
    "/DCIM/100APPLE/IMG_2.MOV": b"video-bytes",
}


class CountingAfc(link.FakeAfc):
    scans = stats = opens = 0

    async def listdir(self, path):
        self.scans += 1
        return await super().listdir(path)

    async def stat(self, path):
        self.stats += 1
        return await super().stat(path)

    async def fopen(self, path, mode):
        self.opens += 1
        return await super().fopen(path, mode)


class CountingBackend(link.FakeBackend):
    async def open(self, serial):
        files = {f"/DCIM/100APPLE/{i}.jpg": b"x" for i in range(10, 10_000)}
        files["/DCIM/100APPLE/new.jpg"] = b"new"
        return CountingAfc(files)

    async def close(self, afc):
        await super().close(afc)
        counts = {"listdir": afc.scans, "stat": afc.stats, "open": afc.opens}
        pathlib.Path(sys.argv[2]).write_text(json.dumps(counts))


def main() -> int:
    backend = CountingBackend() if sys.argv[1:2] == ["--counters"] else link.FakeBackend(FILES)
    try:
        asyncio.run(link.serve(backend))
    except (BrokenPipeError, KeyboardInterrupt):
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
