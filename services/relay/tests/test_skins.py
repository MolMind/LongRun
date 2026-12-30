import asyncio
import base64
import json
import os
import sys
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

sys.path.insert(0, os.path.dirname(os.path.dirname(__file__)))
from server import Relay, Store
from skins import HERE, MOVIES, SEEDS, Skins, encode, movie, png


class SkinTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.key = Ed25519PrivateKey.generate()
        self.market = Skins(self.tmp.name, self.key, "test-admin")

    def catalog(self):
        envelope = json.loads(self.market.request("GET", "/catalog", False, b"")[1])
        payload = base64.b64decode(envelope["payload"])
        self.key.public_key().verify(base64.b64decode(envelope["signature"]), payload)
        return json.loads(payload)

    def test_seeds(self):
        fixture = json.loads((HERE / "skins/fixtures.json").read_bytes())
        self.assertEqual(
            self.catalog(), json.loads(base64.b64decode(fixture["payload"]))
        )
        self.assertEqual([row["id"] for row in self.catalog()], [*SEEDS, *MOVIES])
        self.assertEqual(set(self.market.records["IMiss"]["versions"][0]["files"]), {"cover", "IMiss"})
        for row in self.catalog():
            for slot, asset in row["files"].items():
                mime, data = self.market.request(
                    "GET", "/files/" + asset["sha256"], False, b""
                )
                if slot == "Video":
                    self.assertEqual(mime, "video/mp4")
                    self.assertEqual(movie(data), asset)
                    self.assertEqual(asset["duration"], {"Kon": 7, "Makima": 6, "Blossom": 6.5}[row["id"]])
                else:
                    self.assertEqual(mime, "image/png")
                    self.assertEqual(png(data), asset)

    def test_video_publication(self):
        data = (HERE / "skins/Kon.mp4").read_bytes()
        for bad in (data[:-10], data.replace(b"avc1", b"junk"), data.replace(b"url ", b"urn ")):
            with self.assertRaises(ValueError):
                self.market.upload(bad)
        cover = self.market.records["Kon"]["versions"][0]["files"]["cover"]
        video = self.market.upload(data)
        draft = dict(action="draft", id="Another", name="Test", edition="V", base=0, live=0, template="Video")
        for files in ({"cover": cover, "Video": cover}, {"cover": cover, "Video": dict(video, duration=8)},
                      {"cover": video, "Video": video}):
            with self.assertRaises(ValueError):
                self.market.change(dict(draft, files=files))
        self.market.change(dict(draft, files={"cover": cover, "Video": video}))
        self.market.change(dict(id="Another", base=1, live=0, action="publish", version=1))
        self.assertEqual(self.catalog()[-1]["files"]["Video"], video)

    def test_publish_restore_and_hide(self):
        source = self.catalog()[0]
        draft = dict(source, id="Custom", name="test", action="draft", base=0, live=0)
        self.market.change(draft)
        self.assertEqual(len(self.catalog()), len(SEEDS) + len(MOVIES))
        with self.assertRaises(ValueError):
            self.market.change(draft)
        self.market.change(
            dict(id="Custom", base=1, live=0, action="publish", version=1)
        )
        self.market.change(dict(draft, base=1, live=1, name="next"))
        self.assertEqual(self.catalog()[-1]["name"], "test")
        self.market.change(
            dict(id="Custom", base=2, live=1, action="publish", version=2)
        )
        self.assertEqual(self.catalog()[-1]["name"], "next")
        self.market.change(
            dict(id="Custom", base=2, live=2, action="publish", version=1)
        )
        self.market = Skins(self.tmp.name, self.key, "test-admin")
        self.assertEqual(self.catalog()[-1]["version"], 3)
        self.assertEqual(self.catalog()[-1]["name"], "test")
        self.market.change(
            dict(id="Custom", base=3, live=3, action="publish", version=0)
        )
        self.assertEqual(len(self.catalog()), len(SEEDS) + len(MOVIES))

    def test_reject_invalid_input(self):
        row = dict(self.catalog()[0], action="draft", base=0, live=0, id="New")
        for change in [
            dict(id="../bad"),
            dict(id="dragon"),
            dict(template="script"),
            dict(files={}),
            dict(files=dict(row["files"], script={})),
        ]:
            with self.assertRaises(ValueError):
                self.market.change({**row, **change})
        for data in (b"<script>", (HERE / "skins/Dragon.png").read_bytes()[:-10]):
            with self.assertRaises(ValueError):
                self.market.upload(data)

    async def test_http_auth(self):
        relay = Relay(
            Store(str(Path(self.tmp.name) / "test.db")),
            "ws://localhost/v1/ws",
            "bootstrap",
        )
        with patch.object(Skins, "configured", return_value=self.market):
            ws, http = await relay.start("127.0.0.1", 0, 0, None)
        self.addCleanup(ws.close)
        self.addCleanup(http.close)
        port = http.sockets[0].getsockname()[1]

        async def request(path, token="", method="GET", data=b""):
            reader, writer = await asyncio.open_connection("127.0.0.1", port)
            writer.write(
                (
                    f"{method} /LongRun/v1/skins/{path} HTTP/1.1\r\n"
                    f"Authorization: Bearer {token}\r\nContent-Length: {len(data)}\r\n\r\n"
                ).encode()
                + data
            )
            result = await reader.read()
            writer.close()
            await writer.wait_closed()
            return int(result.split()[1])

        self.assertEqual(await request("metrics"), 401)
        self.assertEqual(await request("metrics", "test-admin"), 200)
        self.assertEqual(await request("events", "", "POST", encode({})), 400)
        self.assertEqual(await request("admin"), 200)
        self.assertEqual(await request("catalog"), 200)
        self.assertEqual(await request("manage", "bootstrap"), 401)
        self.assertEqual(await request("manage", "test-admin"), 200)
        self.assertEqual(await request("manage", "", "POST", encode({})), 401)
        self.assertEqual(await request("upload", "", "POST"), 401)
        self.assertEqual(await request("upload", "test-admin", "POST", b"bad"), 400)
        self.assertEqual(
            await request(
                "upload", "test-admin", "POST", (HERE / "skins/Dragon.png").read_bytes()
            ),
            200,
        )

    def test_usage_totals(self):
        record = dict(event="install", app="0.2.55", skin="Dragon", version=1)
        for bad in [
            dict(account="private"),
            dict(skin="unknown"),
            dict(version=True),
            dict(event="other"),
            dict(total=99),
        ]:
            with self.assertRaises(ValueError):
                self.market.metrics(encode({**record, **bad}))
        for _ in range(2):
            self.market.metrics(encode(record))
        self.market.metrics(encode(dict(event="launch", app="0.2.55")))
        db = sqlite3.connect(self.market.root / "metrics.sqlite3")
        try:
            with db:
                db.execute("INSERT INTO counts VALUES('2000-01-01','launch','dev','',0,100)")
        finally:
            db.close()
        rows = self.market.metrics()["rows"]
        self.assertEqual([r["total"] for r in rows], [2, 1])
        self.assertEqual(
            set(rows[0]), {"event", "app", "skin", "version", "total", "day"}
        )
