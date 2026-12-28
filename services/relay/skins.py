"""Single-process catalog. Published revisions are immutable, including their blobs."""

from __future__ import annotations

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
}
SLOTS = {k: ["cover", k, *v[3:]] for k, v in SEEDS.items()}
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
        desc = png(data)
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
            for desc in files.values():
                require(re.fullmatch("[a-f0-9]{64}", desc["sha256"]))
                require(png((self.root / desc["sha256"]).read_bytes()) == desc)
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

    def request(self, method, path, admin, body):
        with self.lock:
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
                    return "image/png", (self.root / digest).read_bytes()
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

    async def handle(self, method, path, fields, length, reader, writer):
        admin = bool(
            self.token
            and secrets.compare_digest(
                fields.get("authorization", ""), "Bearer " + self.token
            )
        )
        status, mime, data = "200 OK", "application/json", b"{}"
        try:
            if path == "/admin" and method == "GET":
                mime, data = (
                    "text/html; charset=utf-8",
                    (HERE / "skin-admin.html").read_bytes(),
                )
            elif (path in ("/manage", "/upload") or method != "GET") and not admin:
                status = "401 Unauthorized"
            else:
                require(
                    0 <= length <= (LIMIT if admin and path == "/upload" else 65536)
                )
                body = await asyncio.wait_for(reader.readexactly(length), 30)
                mime, data = await asyncio.to_thread(
                    self.request, method, path, admin, body
                )
        except FileNotFoundError:
            status = "404 Not Found"
        except (ValueError, TypeError, AttributeError, KeyError, zlib.error):
            status = "400 Bad Request"
        writer.write(
            f"HTTP/1.1 {status}\r\nContent-Type: {mime}\r\nCache-Control: no-store\r\nX-Frame-Options: DENY\r\nX-Content-Type-Options: nosniff\r\nContent-Length: {len(data)}\r\nConnection: close\r\n\r\n".encode()
        )
        writer.write(data)
        await writer.drain()
