#!/usr/bin/env python3
"""Программа связи justPhotoExplorer с iPhone.

Протокол v1: [UInt32 big endian: длина заголовка][JSON заголовок][byteCount байт данных].
Только чтение. Никаких команд записи или удаления на телефоне нет.
"""
from __future__ import annotations

import json
import os
import struct
import sys
import uuid
from dataclasses import dataclass, field
from typing import Any, Dict, Iterable, List, Optional, Tuple

VERSION = 1
MAX_HEADER = 64 * 1024
MAX_PAYLOAD = 4 * 1024 * 1024
CHUNK_ENTRIES = 500
MAX_LIST_CURSORS = 16

ERROR_CODES = {
    "locked",
    "trustPending",
    "denied",
    "disconnected",
    "missing",
    "readFailed",
    "unsupported",
    "protocol",
}


class LinkError(Exception):
    def __init__(self, code: str, message: str = ""):
        super().__init__(message or code)
        self.code = code if code in ERROR_CODES else "readFailed"
        self.message = message or code


def read_exactly(stream, count: int) -> Optional[bytes]:
    data = b""
    while len(data) < count:
        chunk = stream.read(count - len(data))
        if not chunk:
            return None if not data else data
        data += chunk
    return data


def read_frame(stream) -> Optional[Tuple[dict, bytes]]:
    length_data = read_exactly(stream, 4)
    if length_data is None:
        return None
    if len(length_data) != 4:
        raise LinkError("protocol", "truncated header length")
    header_length = struct.unpack(">I", length_data)[0]
    if header_length == 0 or header_length > MAX_HEADER:
        raise LinkError("protocol", "invalid header length")
    header_data = read_exactly(stream, header_length)
    if header_data is None or len(header_data) != header_length:
        raise LinkError("protocol", "truncated header")
    try:
        header = json.loads(header_data.decode("utf-8"))
    except Exception as exc:
        raise LinkError("protocol", "invalid header json") from exc
    byte_count = header.get("byteCount")
    if not isinstance(byte_count, int) or byte_count < 0 or byte_count > MAX_PAYLOAD:
        raise LinkError("protocol", "invalid payload length")
    payload = b""
    if byte_count:
        payload = read_exactly(stream, byte_count) or b""
        if len(payload) != byte_count:
            raise LinkError("protocol", "truncated payload")
    if header.get("version") != VERSION:
        raise LinkError("protocol", "unsupported version")
    return header, payload


def write_frame(stream, header: dict, payload: bytes = b"") -> None:
    header = dict(header)
    header.setdefault("version", VERSION)
    header["byteCount"] = len(payload)
    encoded = json.dumps(header, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(encoded) > MAX_HEADER:
        raise LinkError("protocol", "header too large")
    stream.write(struct.pack(">I", len(encoded)))
    stream.write(encoded)
    if payload:
        stream.write(payload)
    stream.flush()


def error_response(request_id: Any, session_id: Any, code: str, message: str = "") -> Tuple[dict, bytes]:
    return (
        {
            "version": VERSION,
            "requestID": request_id,
            "sessionID": session_id,
            "kind": "error",
            "errorCode": code if code in ERROR_CODES else "readFailed",
            "message": message[:500],
        },
        b"",
    )


def response_header(request_id: Any, session_id: Any, kind: str, message: Optional[str] = None) -> dict:
    header = {
        "version": VERSION,
        "requestID": request_id,
        "sessionID": session_id,
        "kind": kind,
    }
    if message is not None:
        header["message"] = message
    return header


def validate_components(components: Any) -> List[str]:
    if components is None:
        return []
    if not isinstance(components, list):
        raise LinkError("readFailed", "components must be a list")
    result: List[str] = []
    for component in components:
        if not isinstance(component, str) or component == "":
            raise LinkError("readFailed", "empty path component")
        if component in (".", ".."):
            raise LinkError("readFailed", "relative path component")
        if "\x00" in component or "/" in component or "\\" in component:
            raise LinkError("readFailed", "separator in path component")
        result.append(component)
    return result


def dcim_path(components: Iterable[str]) -> str:
    parts = ["/DCIM"] + list(components)
    return "/".join(parts)


def _mtime(value: Any) -> float:
    if hasattr(value, "timestamp"):
        return float(value.timestamp())
    try:
        return float(value or 0)
    except Exception:
        return 0.0


def metadata_path(kind: str) -> str:
    if kind == "main":
        return "/PhotoData/Photos.sqlite"
    if kind == "wal":
        return "/PhotoData/Photos.sqlite-wal"
    raise LinkError("unsupported", "unknown metadata file")


# --------------------------- Backend ---------------------------


class AfcBackend:
    """Тонкая обёртка над pymobiledevice3. Импорт ленивый: тесты не требуют пакета."""

    def __init__(self) -> None:
        from pymobiledevice3 import usbmux  # type: ignore
        from pymobiledevice3.lockdown import create_using_usbmux  # type: ignore
        from pymobiledevice3.services.afc import AfcService  # type: ignore

        self._usbmux = usbmux
        self._create = create_using_usbmux
        self._afc_class = AfcService
        self._info_cache: Dict[str, dict] = {}

    async def list_usb_devices(self) -> List[dict]:
        devices = []
        for device in await self._usbmux.list_devices():
            connection = getattr(device, "connection_type", "USB")
            is_usb = getattr(device, "is_usb", None)
            if is_usb is False or str(connection).upper() != "USB":
                continue
            serial = getattr(device, "serial", None) or getattr(device, "udid", None)
            if not serial:
                continue
            cached = self._info_cache.get(serial, {})
            devices.append(
                {
                    "serial": serial,
                    "model": cached.get("model"),
                    "label": cached.get("label") or "iPhone",
                }
            )
        return devices

    def device_info(self, serial: str) -> dict:
        return dict(self._info_cache.get(serial, {}))

    async def open(self, serial: str):
        lockdown = await self._create(serial=serial, connection_type="USB")
        self._cache_device_info(serial, lockdown)
        afc = await self._afc_class(lockdown=lockdown).__aenter__()
        return afc

    def _cache_device_info(self, serial: str, lockdown) -> None:
        values = getattr(lockdown, "all_values", None) or {}
        name = values.get("DeviceName")
        if not isinstance(name, str) or not name.strip():
            name = None
        model = None
        try:
            model = lockdown.display_name
        except Exception:
            pass
        if not model:
            model = values.get("ProductType")
        if name or model:
            self._info_cache[serial] = {"label": name or "iPhone", "model": model}

    async def close(self, afc) -> None:
        try:
            await afc.__aexit__(None, None, None)
        except Exception:
            pass


class FakeBackend:
    """Имитатор AFC для протокольных тестов. Пути в аргументах не нужны."""

    def __init__(self, files: Optional[Dict[str, bytes]] = None):
        self.files = dict(files or {})

    async def list_usb_devices(self) -> List[dict]:
        return [{"serial": "FAKE-SERIAL", "model": "iPhone", "label": "iPhone"}]

    async def open(self, serial: str):
        return FakeAfc(self.files)

    def device_info(self, serial: str) -> dict:
        return {"label": "iPhone", "model": "iPhone"}

    async def close(self, afc) -> None:
        await afc.close()


@dataclass
class FakeStat:
    size: int
    mtime: float
    is_dir: bool = False


class FakeAfc:
    def __init__(self, files: Dict[str, bytes]):
        self.files = files
        self.handles: Dict[int, Any] = {}
        self.next_handle = 1

    async def listdir(self, path: str) -> List[str]:
        prefix = path.rstrip("/") + "/"
        return sorted({key[len(prefix):].split("/")[0] for key in self.files if key.startswith(prefix)})

    async def stat(self, path: str) -> dict:
        if path in self.files:
            return {"st_size": len(self.files[path]), "st_mtime": 1_700_000_000, "st_ifmt": "S_IFREG"}
        prefix = path.rstrip("/") + "/"
        if any(key.startswith(prefix) for key in self.files):
            return {"st_size": 0, "st_mtime": 1_700_000_000, "st_ifmt": "S_IFDIR"}
        raise LinkError("missing", "not found")

    async def fopen(self, path: str, mode: str):
        if "w" in mode or "a" in mode or "+" in mode:
            raise LinkError("unsupported", "write mode is not allowed")
        if path not in self.files:
            raise LinkError("missing", "not found")
        handle = FakeFile(self.files[path])
        identifier = self.next_handle
        self.next_handle += 1
        self.handles[identifier] = handle
        return identifier

    async def fread(self, identifier: int, limit: int) -> bytes:
        handle = self.handles.get(identifier)
        if handle is None:
            raise LinkError("readFailed", "unknown handle")
        return handle.read(limit)[0]

    async def pread(self, identifier: int, limit: int, offset: int) -> bytes:
        handle = self.handles.get(identifier)
        if handle is None:
            raise LinkError("readFailed", "unknown handle")
        return handle.pread(offset, limit)

    async def fclose(self, identifier: int) -> None:
        self.handles.pop(identifier, None)

    async def close_file(self, identifier: int) -> None:
        await self.fclose(identifier)

    async def close(self) -> None:
        self.handles.clear()


class FakeFile:
    def __init__(self, data: bytes):
        self.data = data
        self.position = 0

    def read(self, limit: int) -> Tuple[bytes, int]:
        start = self.position
        block = self.data[start:start + limit]
        self.position += len(block)
        return block, start

    def pread(self, offset: int, limit: int) -> bytes:
        return self.data[offset:offset + limit]

    def tell(self) -> int:
        return self.position

    def seek(self, offset: int) -> None:
        self.position = offset


# --------------------------- Server ---------------------------


@dataclass
class Handle:
    afc: Any
    mode: str
    file: Any
    size: int
    path: str
    position: int = 0
    use_seek: bool = False

    async def read_at(self, offset: int, limit: int) -> bytes:
        if not self.use_seek:
            try:
                return await self.afc.pread(self.file, limit, offset)
            except Exception as exc:
                # Только AFC OP_NOT_SUPPORTED. Ошибки кабеля не разрешают повторное чтение.
                if getattr(exc, "status", None) != 15:
                    raise
                self.use_seek = True
        # Сохраняем позицию основного дескриптора для последовательного чтения.
        other = await self.afc.fopen(self.path, "r")
        try:
            await self.afc.fseek(other, offset)
            if await self.afc.ftell(other) != offset:
                raise LinkError("readFailed", "seek failed")
            return await self.afc.fread(other, limit)
        finally:
            await self.afc.fclose(other)


@dataclass
class Session:
    backend: Any = None
    afc: Any = None
    stable_id: str = ""
    session_id: int = 0
    handles: Dict[int, Handle] = field(default_factory=dict)
    next_handle: int = 1
    list_cache: Dict[str, Tuple[str, List[str], int]] = field(default_factory=dict)

    async def close(self) -> None:
        for handle in list(self.handles.values()):
            try:
                await handle.afc.fclose(handle.file)
            except Exception:
                pass
        self.handles.clear()
        self.list_cache.clear()
        if self.afc is not None and self.backend is not None:
            await self.backend.close(self.afc)
        self.afc = None


class Server:
    def __init__(self, backend: Any, session: Optional[Session] = None):
        self.backend = backend
        self.session = session or Session()
        self.devices: Dict[str, dict] = {}

    async def handle(self, header: dict, payload: bytes) -> Tuple[dict, bytes]:
        request_id = header.get("requestID")
        session_id = header.get("sessionID", 0)
        kind = header.get("kind")
        if not isinstance(request_id, int):
            return error_response(request_id, session_id, "protocol", "missing requestID")
        try:
            body = json.loads(payload.decode("utf-8")) if payload else {}
        except Exception:
            return error_response(request_id, session_id, "protocol", "invalid body")
        try:
            if kind == "hello":
                return self.hello(request_id, session_id, body)
            if kind == "devices":
                return await self.devices_response(request_id, session_id)
            if kind == "connect":
                return await self.connect(request_id, session_id, body)
            if kind == "disconnect":
                return await self.disconnect(request_id, session_id)
            if session_id != self.session.session_id or self.session.afc is None:
                raise LinkError("disconnected", "no active session")
            if kind == "list":
                return await self.list_directory(request_id, session_id, body)
            if kind == "probe":
                return await self.probe_directory(request_id, session_id, body)
            if kind == "stat":
                return await self.stat_entry(request_id, session_id, body)
            if kind == "open":
                return await self.open_entry(request_id, session_id, body, metadata=False)
            if kind == "openMetadata":
                return await self.open_entry(request_id, session_id, body, metadata=True)
            if kind == "statMetadata":
                return await self.stat_metadata(request_id, session_id, body)
            if kind == "read":
                return await self.read_entry(request_id, session_id, body, at=False)
            if kind == "readAt":
                return await self.read_entry(request_id, session_id, body, at=True)
            if kind == "hashRange":
                return await self.hash_range(request_id, session_id, body)
            if kind == "close":
                return await self.close_entry(request_id, session_id, body)
            raise LinkError("unsupported", "unknown request")
        except LinkError as exc:
            return error_response(request_id, session_id, exc.code, exc.message)
        except Exception as exc:  # без путей и идентификаторов в тексте
            return error_response(request_id, session_id, map_exception(exc), exc.__class__.__name__)

    def hello(self, request_id: Any, session_id: Any, body: dict) -> Tuple[dict, bytes]:
        return (
            response_header(request_id, session_id, "hello"),
            json.dumps({"version": VERSION, "capabilities": ["readAt", "hashRange"]}).encode("utf-8"),
        )

    def _backend_device_info(self, serial: Any) -> dict:
        if not serial:
            return {}
        getter = getattr(self.backend, "device_info", None)
        if getter is None:
            return {}
        try:
            return getter(serial) or {}
        except Exception:
            return {}

    async def devices_response(self, request_id: Any, session_id: Any) -> Tuple[dict, bytes]:
        devices = []
        for item in await self.backend.list_usb_devices():
            info = self._backend_device_info(item.get("serial"))
            temporary = uuid.uuid4().hex
            self.devices[temporary] = item
            devices.append(
                {
                    "temporaryID": temporary,
                    "label": info.get("label") or item.get("label") or "iPhone",
                    "model": info.get("model") or item.get("model"),
                    "serial": item.get("serial"),
                    "connectionType": "USB",
                }
            )
        return response_header(request_id, session_id, "devices"), json.dumps(devices).encode("utf-8")

    async def connect(self, request_id: Any, session_id: Any, body: dict) -> Tuple[dict, bytes]:
        temporary_id = body.get("temporaryID")
        item = self.devices.get(temporary_id)
        if item is None:
            raise LinkError("missing", "device not found")
        await self.session.close()
        afc = await self.backend.open(item["serial"])
        self.session.afc = afc
        self.session.backend = self.backend
        self.session.stable_id = item["serial"]
        self.session.session_id = uuid.uuid4().int & ((1 << 53) - 1) or 1
        self.session.handles.clear()
        info = self._backend_device_info(item.get("serial"))
        payload = {
            "stableID": self.session.stable_id,
            "displayName": info.get("label") or item.get("label") or "iPhone",
            "model": info.get("model") or item.get("model"),
            "serial": item.get("serial"),
            "sessionID": self.session.session_id,
        }
        return response_header(request_id, session_id, "connect"), json.dumps(payload).encode("utf-8")

    async def disconnect(self, request_id: Any, session_id: Any) -> Tuple[dict, bytes]:
        await self.session.close()
        self.session.session_id = 0
        return response_header(request_id, session_id, "disconnect"), json.dumps({"closed": True}).encode("utf-8")

    def _save_listing(self, path, names, start):
        cache = self.session.list_cache
        if len(cache) >= MAX_LIST_CURSORS:
            cache.pop(next(iter(cache)))
        cursor = uuid.uuid4().hex
        cache[cursor] = (path, names, start)
        return cursor

    async def list_directory(self, request_id: Any, session_id: Any, body: dict) -> Tuple[dict, bytes]:
        components = validate_components(body.get("components"))
        path = dcim_path(components)
        cursor = body.get("cursor")
        if cursor is None:
            # Новый обход получает актуальные имена. Параллельные обходы независимы.
            try:
                names = sorted(await self.session.afc.listdir(path))
            except Exception as exc:
                raise LinkError(map_exception(exc), "list failed") from exc
            start = 0
        else:
            saved = self.session.list_cache.get(cursor) if isinstance(cursor, str) else None
            if saved is None or saved[0] != path:
                raise LinkError("readFailed", "invalid list cursor")
            _, names, start = self.session.list_cache.pop(cursor)
        # Для сверки имён не нужны запросы свойств к AFC.
        names_only = body.get("namesOnly") is True
        count = 32 if body.get("background") is True and not names_only else CHUNK_ENTRIES
        page = names[start:start + count]
        done = start + count >= len(names)
        next_cursor = None if done else self._save_listing(path, names, start + count)
        payload = {"entries": [], "done": done, "cursor": next_cursor}
        if names_only:
            payload["names"] = page
            return response_header(request_id, session_id, "list"), json.dumps(payload, ensure_ascii=False).encode("utf-8")
        for name in page:
            child = path.rstrip("/") + "/" + name
            try:
                stat = await self.session.afc.stat(child)
            except Exception:
                stat = {}
            is_dir = str(stat.get("st_ifmt", "")).upper() == "S_IFDIR"
            payload["entries"].append(
                {
                    "name": name,
                    "type": "" if is_dir else os.path.splitext(name)[1].lstrip("."),
                    "size": int(stat["st_size"]) if stat.get("st_size") is not None else None,
                    "modified": _mtime(stat.get("st_mtime")),
                    "isDirectory": is_dir,
                }
            )
        return response_header(request_id, session_id, "list"), json.dumps(payload, ensure_ascii=False).encode("utf-8")

    async def probe_directory(self, request_id: Any, session_id: Any, body: dict) -> Tuple[dict, bytes]:
        components = validate_components(body.get("components"))
        path = dcim_path(components)
        try:
            names = await self.session.afc.listdir(path)
        except Exception as exc:
            raise LinkError(map_exception(exc), "probe failed") from exc
        visible = [name for name in names if not str(name).startswith(".")]
        payload = {"hasEntries": bool(visible)}
        if visible and body.get("prepareList") is True:
            payload["cursor"] = self._save_listing(path, sorted(names), 0)
        return response_header(request_id, session_id, "probe"), json.dumps(payload).encode("utf-8")

    async def stat_entry(self, request_id: Any, session_id: Any, body: dict) -> Tuple[dict, bytes]:
        components = validate_components(body.get("components"))
        path = dcim_path(components)
        try:
            stat = await self.session.afc.stat(path)
        except Exception as exc:
            raise LinkError(map_exception(exc), "stat failed") from exc
        is_dir = str(stat.get("st_ifmt", "")).upper() == "S_IFDIR"
        name = components[-1] if components else ""
        payload = {
            "type": "" if is_dir else os.path.splitext(name)[1].lstrip("."),
            "size": int(stat["st_size"]) if stat.get("st_size") is not None else None,
            "modified": _mtime(stat.get("st_mtime")),
            "isDirectory": is_dir,
        }
        return response_header(request_id, session_id, "stat"), json.dumps(payload).encode("utf-8")

    async def stat_metadata(self, request_id: Any, session_id: Any, body: dict) -> Tuple[dict, bytes]:
        path = metadata_path(body.get("kind", ""))
        try:
            stat = await self.session.afc.stat(path)
        except Exception as exc:
            code = map_exception(exc)
            # Для доверия к кэшу необходимо подтверждённое отсутствие журнала.
            if code == "missing" and not is_file_missing(exc):
                code = "readFailed"
            raise LinkError(code, "metadata stat failed") from exc
        payload = {
            "type": "sqlite",
            "size": int(stat["st_size"]) if stat.get("st_size") is not None else None,
            "modified": _mtime(stat.get("st_mtime")) or None,
            "isDirectory": False,
        }
        return response_header(request_id, session_id, "statMetadata"), json.dumps(payload).encode("utf-8")

    async def open_entry(self, request_id: Any, session_id: Any, body: dict, metadata: bool) -> Tuple[dict, bytes]:
        if metadata:
            path = metadata_path(body.get("kind", ""))
        else:
            components = validate_components(body.get("components"))
            path = dcim_path(components)
        try:
            stat = await self.session.afc.stat(path)
            identifier = await self.session.afc.fopen(path, "r")
        except Exception as exc:
            raise LinkError(map_exception(exc), "open failed") from exc
        handle_id = self.session.next_handle
        self.session.next_handle += 1
        self.session.handles[handle_id] = Handle(
            afc=self.session.afc,
            mode="r",
            file=identifier,
            size=int(stat.get("st_size", 0) or 0),
            path=path,
        )
        payload = {"handle": handle_id, "size": int(stat.get("st_size", 0) or 0)}
        return response_header(request_id, session_id, "open"), json.dumps(payload).encode("utf-8")

    async def read_entry(self, request_id: Any, session_id: Any, body: dict, at: bool) -> Tuple[dict, bytes]:
        handle_id = body.get("handle")
        handle = self.session.handles.get(handle_id)
        if handle is None:
            raise LinkError("readFailed", "unknown handle")
        limit = body.get("limit", 0)
        if not isinstance(limit, int) or limit < 0 or limit > 1024 * 1024:
            raise LinkError("readFailed", "invalid limit")
        try:
            if at:
                offset = body.get("offset", 0)
                if not isinstance(offset, int) or offset < 0 or offset > (1 << 63) - 1:
                    raise LinkError("readFailed", "invalid offset")
                if offset > handle.size or limit > (1 << 63) - 1 - offset:
                    raise LinkError("readFailed", "invalid range")
                data = await handle.read_at(offset, limit)
                start_offset = offset
            else:
                start_offset = handle.position
                data = await handle.afc.fread(handle.file, limit)
                if isinstance(data, str):
                    data = data.encode("utf-8")
                handle.position = start_offset + len(data)
        except LinkError:
            raise
        except Exception as exc:
            raise LinkError("readFailed", "read failed") from exc
        data = bytes(data)
        size = handle.size
        new_offset = start_offset + len(data)
        eof = new_offset >= size
        meta = json.dumps({"offset": start_offset, "length": len(data), "eof": eof})
        return response_header(request_id, session_id, "readAt" if at else "read", message=meta), data
    async def hash_range(self, request_id: Any, session_id: Any, body: dict) -> Tuple[dict, bytes]:
        components = validate_components(body.get("components"))
        path = dcim_path(components)
        offset = body.get("offset", 0)
        length = body.get("length", 0)
        if not isinstance(offset, int) or not isinstance(length, int) or offset < 0 or length < 0:
            raise LinkError("readFailed", "invalid range")
        if any(part.startswith("PhotoData") for part in components):
            raise LinkError("unsupported", "hashRange is not allowed for metadata")
        get_hash = getattr(self.session.afc, "get_file_hash_range", None)
        if get_hash is None:
            raise LinkError("unsupported", "hashRange is not supported")
        try:
            result = await get_hash(path, offset, length)
        except Exception as exc:
            if "not supported" in str(exc).lower() or "unsupported" in str(exc).lower():
                raise LinkError("unsupported", "hashRange is not supported") from exc
            raise LinkError("readFailed", "hashRange failed") from exc
        if isinstance(result, str):
            digest = bytes.fromhex(result)
        else:
            digest = bytes(result)
        if len(digest) != 20:
            raise LinkError("readFailed", "unexpected hash length")
        return response_header(request_id, session_id, "hashRange"), digest

    async def close_entry(self, request_id: Any, session_id: Any, body: dict) -> Tuple[dict, bytes]:
        handle_id = body.get("handle")
        handle = self.session.handles.pop(handle_id, None)
        if handle is not None:
            try:
                await handle.afc.fclose(handle.file)
            except Exception:
                pass
        return response_header(request_id, session_id, "close"), json.dumps({"closed": True}).encode("utf-8")


def is_file_missing(exc: Exception) -> bool:
    if isinstance(exc, LinkError):
        return exc.code == "missing"
    status = getattr(exc, "status", None)
    return (isinstance(exc, FileNotFoundError) or exc.__class__.__name__ == "AfcFileNotFoundError"
            or getattr(status, "name", None) == "OBJECT_NOT_FOUND")


def map_exception(exc: Exception) -> str:
    if isinstance(exc, LinkError):
        return exc.code
    if is_file_missing(exc):
        return "missing"
    text = f"{exc.__class__.__name__}: {exc}".lower()
    if "password" in text or "locked" in text or "passcode" in text:
        return "locked"
    if "trust" in text:
        return "trustPending"
    if "denied" in text or "permission" in text or "not allowed" in text:
        return "denied"
    if "not found" in text or "no such file" in text or "missing" in text:
        return "missing"
    if "disconnect" in text or "connection" in text or "usbmux" in text:
        return "disconnected"
    if "unsupported" in text or "not supported" in text:
        return "unsupported"
    return "readFailed"


async def serve(backend: Any, stdin=None, stdout=None) -> None:
    stdin = stdin or sys.stdin.buffer
    stdout = stdout or sys.stdout.buffer
    server = Server(backend)
    while True:
        frame = read_frame(stdin)
        if frame is None:
            break
        header, payload = frame
        if header.get("kind") == "shutdown":
            break
        response, data = await server.handle(header, payload)
        write_frame(stdout, response, data)
    await server.session.close()


def main() -> int:
    try:
        backend = AfcBackend()
    except Exception as exc:
        # Программа запускается, но устройства не найдутся; текст без путей.
        class EmptyBackend:
            def list_usb_devices(self):
                return []

            async def open(self, serial):
                raise LinkError("unsupported", "pymobiledevice3 is unavailable")

            async def close(self, afc):
                return None

        backend = EmptyBackend()
        _ = exc
    import asyncio

    try:
        asyncio.run(serve(backend))
    except (BrokenPipeError, KeyboardInterrupt):
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
