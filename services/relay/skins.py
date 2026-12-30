"""Single-process catalog. Published revisions are immutable, including their blobs."""

from __future__ import annotations

import sqlite3
import distribution
from releases import Conflict, Releases
from datetime import datetime, timezone, timedelta
import asyncio
import base64
import hashlib
import json
import os
import re
import secrets
import struct
import threading
import zlib
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

HERE = Path(__file__).resolve().parent
SEEDS = {
    "Dragon": ("星芒觉醒 2.0", "龙娘版", "Starfall"),
    "Whale": ("一拳清零", "鲸娘版", "Smash", "Punch"),
    "Eclipse": ("永夜降临", "龙娘 × 鲸娘", "Nightfall", "Midnight"),
    "Eyes": ("双瞳觉醒", "佐助", "Awakening", "Gaze"),
    "Limitless": ("虚式 · 茈", "五条悟", "LimitlessCover", "Violet", "Ink"),
    "Crows": ("鸦影月读", "宇智波鼬", "CrowsCover", "Seal", "Plumage"),
    "Meadow": ("暮光书页", "Claude · 写实", "MeadowCover", "Sunlit"),
    "Daisy": ("Bug 止步", "Claude · 卡通", "DaisyCover"),
    "IMiss": ("初雪来信", "爱妳斯", "IMissCover"),
}
SLOTS = {k: ["cover", k, *v[3:]] for k, v in SEEDS.items()}
SLOTS["Video"] = ["cover", "Video"]
MOVIES = {
    "Kon": ("叩", "狐狸恶魔"),
    "Makima": ("支配号外", "玛奇玛版"),
    "Blossom": ("花与瞳", "雷塞 × 玛奇玛"),
}
LIMIT = 12 * 1024 * 1024


def require(ok):
    if not ok:
        raise ValueError("invalid skin")


def png(data):
    require(45 <= len(data) <= LIMIT and data[:16] == b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR")
    w, h, depth, color, compression, filters, interlace = struct.unpack(
        ">IIBBBBB", data[16:29]
    )
    require(0 < w <= 4096 and 0 < h <= 4096 and w * h <= 8388608)
    require(depth == 8 and color in (2, 6) and compression == filters == interlace == 0)
    pos, blocks = 8, []
    while pos + 12 <= len(data):
        end = pos + 8 + int.from_bytes(data[pos : pos + 4], "big")
        kind = data[pos + 4 : pos + 8]
        require(
            end + 4 <= len(data)
            and zlib.crc32(data[pos + 4 : end])
            == int.from_bytes(data[end : end + 4], "big")
        )
        require(kind != b"acTL")
        if kind == b"IDAT":
            blocks.append(data[pos + 8 : end])
        pos = end + 4
        if kind == b"IEND":
            break
    require(kind == b"IEND" and pos == len(data))
    size = h * (1 + w * (3 if color == 2 else 4))
    stream = zlib.decompressobj()
    require(len(stream.decompress(b"".join(blocks), size + 1)) == size and stream.eof)
    return {"sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}


def boxes(data):
    """Read bounded ISO BMFF boxes, including AVAssetWriter's 64-bit mdat."""
    pos = 0
    while pos < len(data):
        require(len(data) - pos >= 8)
        size, kind = struct.unpack_from(">I4s", data, pos)
        header = 8
        if size == 1:
            require(len(data) - pos >= 16)
            size = struct.unpack_from(">Q", data, pos + 8)[0]
            header = 16
        require(header <= size <= len(data) - pos)
        yield kind, data[pos + header : pos + size]
        pos += size


def box(data, kind):
    found = None
    for name, body in boxes(data):
        if name == kind:
            require(found is None)
            found = body
    require(found is not None)
    return found


def movie(data):
    # Single local H.264 track. The Mac checks actual decodability before install.
    require(64 <= len(data) <= LIMIT and data[4:8] == b"ftyp")
    source = memoryview(data)
    require(bytes(box(source, b"ftyp")[:4]) in (b"mp42", b"mp41", b"isom", b"avc1"))
    require(len(box(source, b"mdat")) > 0)
    moov = box(source, b"moov")
    header = box(moov, b"mvhd")
    require(len(header) >= 20 and header[0] == 0)
    scale, length = struct.unpack_from(">II", header, 12)
    require(0 < scale <= length <= 12 * scale)
    media = box(box(moov, b"trak"), b"mdia")
    require(box(media, b"hdlr")[8:12] == b"vide")
    info = box(media, b"minf")
    ref = box(box(info, b"dinf"), b"dref")
    require(int.from_bytes(ref[4:8], "big") == 1 and box(ref[8:], b"url ") == b"\0\0\0\1")
    desc = box(box(info, b"stbl"), b"stsd")
    require(int.from_bytes(desc[4:8], "big") == 1)
    track = box(desc[8:], b"avc1")
    require(len(track) >= 78 and len(box(track[78:], b"avcC")) > 0)
    w, h = struct.unpack_from(">HH", track, 24)
    require(0 < w <= 4096 and 0 < h <= 4096 and w * h <= 8388608)
    return {"sha256": hashlib.sha256(data).hexdigest(), "size": len(data), "duration": length / scale}


def encode(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode()


def atomic(path, data):
    tmp = path.with_suffix(".tmp")
    tmp.write_bytes(data)
    tmp.replace(path)


class Skins:
    def __init__(self, root, key, token):
        self.root = Path(root)
        self.root.mkdir(parents=True, exist_ok=True)
        self.key = key
        self.token = token
        self.downloads = os.getenv("LONGRUN_DOWNLOAD_DIR")
        self.agent_tokens = {scope: os.getenv("LONGRUN_AGENT_" + scope.upper()) for scope in ("skins", "releases")}
        self.releases = Releases(os.environ["LONGRUN_RELEASE_DIR"]) if os.getenv("LONGRUN_RELEASE_DIR") else None
        self.lock = threading.Lock()
        self.state = self.root / "catalog.json"
        if not self.state.exists():
            records = {}
            for template, (name, edition, cover, *extras) in SEEDS.items():
                files = {}
                for slot in SLOTS[template]:
                    stem = cover if slot == "cover" else slot
                    files[slot] = self.upload(
                        (HERE / "skins" / (stem + ".png")).read_bytes()
                    )
                item = dict(
                    id=template,
                    template=template,
                    name=name,
                    edition=edition,
                    files=files,
                    version=1,
                )
                records[template] = dict(live=1, versions=[item])
            for ident, (name, edition) in MOVIES.items():
                files = {
                    "cover": self.upload((HERE / "skins" / (ident + "Cover.png")).read_bytes()),
                    "Video": self.upload((HERE / "skins" / (ident + ".mp4")).read_bytes()),
                }
                item = dict(id=ident, template="Video", name=name, edition=edition, files=files, version=1)
                records[ident] = dict(live=1, versions=[item])
            atomic(self.state, encode(records))
        self.records = json.loads(self.state.read_bytes())

    @classmethod
    def configured(cls):
        raw = os.getenv("LONGRUN_SKIN_KEY")
        if raw:
            key = Ed25519PrivateKey.from_private_bytes(
                base64.b64decode(raw, validate=True)
            )
            return cls(
                os.getenv("LONGRUN_SKIN_DIR", "data/skins"),
                key,
                os.getenv("LONGRUN_SKIN_ADMIN"),
            )

    def upload(self, data):
        desc = movie(data) if data[4:8] == b"ftyp" else png(data)
        atomic(self.root / desc["sha256"], data)
        return desc

    def change(self, data):
        ident = data["id"]
        require(re.fullmatch("[A-Za-z][A-Za-z0-9_-]{0,47}", ident))
        require(
            not any(k != ident and k.lower() == ident.lower() for k in self.records)
        )
        record = self.records.get(ident, dict(live=0, versions=[]))
        versions = record["versions"]
        require(data["base"] == len(versions) and data["live"] == record["live"])
        if data["action"] == "draft":
            template = data["template"]
            require(
                template in SLOTS
                and (not versions or versions[0]["template"] == template)
            )
            name, edition = data["name"].strip(), data["edition"].strip()
            require(0 < len(name) <= 24 and 0 < len(edition) <= 24)
            files = data["files"]
            require(set(files) == set(SLOTS[template]))
            for slot, desc in files.items():
                require(re.fullmatch("[a-f0-9]{64}", desc["sha256"]))
                validate = movie if slot == "Video" else png
                require(validate((self.root / desc["sha256"]).read_bytes()) == desc)
            require(files["cover"]["size"] <= 2 * 1024 * 1024)
            item = dict(
                id=ident,
                template=template,
                name=name,
                edition=edition,
                files=files,
                version=len(versions) + 1,
            )
            versions = versions + [item]
            live = record["live"]
        else:
            require(data["action"] == "publish" and versions)
            live = data["version"]
            require(type(live) is int and 0 <= live <= len(versions))
            # Reissue a previous revision with a monotonic version for existing clients.
            if live and live < len(versions):
                live, versions = (
                    len(versions) + 1,
                    versions + [dict(versions[live - 1], version=len(versions) + 1)],
                )
        updated = {**self.records, ident: dict(live=live, versions=versions)}
        require(len(updated) <= 512)
        atomic(self.state, encode(updated))
        self.records = updated

    def metrics(self, body=None, query=""):
        today = datetime.now(timezone.utc).date()
        event = None
        if body is not None:
            row = json.loads(body)
            require(isinstance(row, dict))
            event = row["event"]
            require(event in ("launch", "install", "update", "preview", "apply", "play", "remove", "app_install"))
            require(re.fullmatch(r"dev|" + distribution.VERSION, row["app"]))
            skin, version = row.get("skin", ""), row.get("version", 0)
            if event == "launch":
                require(set(row) == {"event", "app"})
            elif event != "app_install":
                require(
                    set(row) == {"event", "app", "skin", "version"}
                    and skin in self.records
                    and type(version) is int
                    and 1 <= version <= len(self.records[skin]["versions"])
                )
        db = sqlite3.connect(self.root / "metrics.sqlite3")
        try:
            with db:
                db.execute("""CREATE TABLE IF NOT EXISTS counts (
                    day TEXT, event TEXT, app TEXT, skin TEXT, version INTEGER, total INTEGER,
                    PRIMARY KEY(day,event,app,skin,version))""")
                db.execute(
                    "DELETE FROM counts WHERE day < ?",
                    ((today - timedelta(days=89)).isoformat(),),
                )
                distribution.prepare(db, today)
                if event == "app_install":
                    distribution.installed(db, today, row)
                    return {"ok": True}
                if event:
                    db.execute(
                        """INSERT INTO counts VALUES(?,?,?,?,?,1)
                        ON CONFLICT(day,event,app,skin,version) DO UPDATE SET total=total+1""",
                        (today.isoformat(), event, row["app"], skin, version),
                    )
                    return {"ok": True}
                db.row_factory = sqlite3.Row
                result = distribution.report(db, query)
                result["downloadsEnabled"] = bool(self.downloads and Path(self.downloads).is_dir())
                return result
        finally:
            db.close()

    def request(self, method, path, admin, body, query=""):
        with self.lock:
            if path == "/events" and method == "POST":
                return "application/json", encode(self.metrics(body))
            if admin and path == "/metrics" and method == "GET":
                return "application/json", encode(self.metrics(query=query))
            live = [
                r["versions"][r["live"] - 1] for r in self.records.values() if r["live"]
            ]
            if method == "GET" and path == "/catalog":
                payload = encode(live)
                return "application/json", encode(
                    dict(
                        payload=base64.b64encode(payload).decode(),
                        signature=base64.b64encode(self.key.sign(payload)).decode(),
                    )
                )
            if method == "GET" and re.fullmatch("/files/[a-f0-9]{64}", path):
                digest = path[7:]
                if admin or any(
                    f["sha256"] == digest
                    for item in live
                    for f in item["files"].values()
                ):
                    data = (self.root / digest).read_bytes()
                    return ("video/mp4" if data[4:8] == b"ftyp" else "image/png"), data
            if admin:
                if method == "POST" and path == "/upload":
                    return "application/json", encode(self.upload(body))
                if method == "POST" and path == "/manage":
                    self.change(json.loads(body))
                if path == "/manage" and method in ("GET", "POST"):
                    return "application/json", encode(
                        dict(records=self.records, slots=SLOTS)
                    )
            raise FileNotFoundError

    async def handle(self, method, path, fields, length, reader, writer, query=""):
        admin = bool(
            self.token
            and secrets.compare_digest(
                fields.get("authorization", ""), "Bearer " + self.token
            )
        )
        scope = "releases" if path in ("/releases", "/releases/upload") else "skins"
        agent = self.agent_tokens[scope]
        automated = bool(agent and secrets.compare_digest(
            fields.get("authorization", ""), "Bearer " + agent
        ) and path != "/metrics")
        admin = admin or automated
        status, mime, data = "200 OK", "application/json", b"{}"
        try:
            if path == "/admin" and method == "GET":
                mime, data = (
                    "text/html; charset=utf-8",
                    (HERE / "skin-admin.html").read_bytes(),
                )
            elif scope == "releases":
                if not admin:
                    status = "401 Unauthorized"
                elif not self.releases:
                    status = "503 Service Unavailable"
                else:
                    data = encode(await self.releases.handle(
                        method, path, length, reader, "agent" if automated else "admin"
                    ))
            elif path == "/events" and method == "POST":
                require(
                    0 < length <= 512
                    and fields.get("content-type") == "application/json"
                )
                body = await asyncio.wait_for(reader.readexactly(length), 5)
                mime, data = await asyncio.to_thread(
                    self.request, method, path, False, body
                )
            elif (
                path in ("/manage", "/upload", "/metrics") or method != "GET"
            ) and not admin:
                status = "401 Unauthorized"
            else:
                require(
                    0 <= length <= (LIMIT if admin and path == "/upload" else 65536)
                )
                body = await asyncio.wait_for(reader.readexactly(length), 30)
                mime, data = await asyncio.to_thread(
                    self.request, method, path, admin, body, query
                )
        except Conflict as error:
            status, data = "409 Conflict", encode({"error": str(error)})
        except (TimeoutError, asyncio.IncompleteReadError):
            status = "408 Request Timeout"
        except FileNotFoundError:
            status = "404 Not Found"
        except (ValueError, TypeError, AttributeError, KeyError, zlib.error):
            status = "400 Bad Request"
            if scope == "releases":
                data = encode({"error": "版本、策略或安装包无效，请检查后重试。"})
        writer.write(
            f"HTTP/1.1 {status}\r\nContent-Type: {mime}\r\nCache-Control: no-store\r\nX-Frame-Options: DENY\r\nX-Content-Type-Options: nosniff\r\nContent-Length: {len(data)}\r\nConnection: close\r\n\r\n".encode()
        )
        writer.write(data)
        await writer.drain()
