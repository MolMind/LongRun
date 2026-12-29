"""Loopback delivery, retention and exact de-duplication across versions."""
import asyncio
from contextlib import closing
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest.mock import patch

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import distribution
from server import Relay, Store
from skins import Skins, encode


def installation(receipt="a", client="c", source="website", app="0.2.62"):
    return dict(event="app_install", app=app, receipt=receipt * 32, client=client * 32, source=source)


class DistributionTest(unittest.IsolatedAsyncioTestCase):
    bundle = bytes(range(256)) * 4096
    path = "/LongRun/LongRun-0.2.62.dmg"
    service = "/LongRun/v1/skins/"

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.archive = self.root / "LongRun-0.2.62.dmg"
        self.archive.write_bytes(self.bundle)
        market = self.root / "market"
        market.mkdir()
        (market / "catalog.json").write_text("{}")
        self.market = Skins(market, Ed25519PrivateKey.generate(), "local-admin")
        self.market.downloads = str(self.root)
        self.db = market / "metrics.sqlite3"

    async def start(self):
        relay = Relay(Store(str(self.root / "relay.db")), "ws://localhost/v1/ws", "bootstrap")
        with patch.object(Skins, "configured", return_value=self.market):
            ws, http = await relay.start("127.0.0.1", 0, 0, None)
        self.addCleanup(ws.close)
        self.addCleanup(http.close)
        self.port = http.sockets[0].getsockname()[1]

    async def request(self, path=None, method="GET", headers=None, report=None):
        reader, writer = await asyncio.open_connection("127.0.0.1", self.port)
        body = encode(report) if report else b""
        lines = [f"{method} {path or self.path} HTTP/1.1", f"Content-Length: {len(body)}",
                 "Content-Type: application/json", *(headers or [])]
        writer.write(("\r\n".join(lines) + "\r\n\r\n").encode() + body)
        data = await asyncio.wait_for(reader.read(), 10)
        writer.close()
        await writer.wait_closed()
        head, content = data.split(b"\r\n\r\n", 1)
        status, *lines = head.decode().split("\r\n")
        return int(status.split()[1]), dict(line.split(": ", 1) for line in lines), content

    async def test_full_download_and_cookie(self):
        await self.start()
        code, headers, data = await self.request()
        self.assertEqual((code, data), (200, self.bundle))
        self.assertEqual(headers["Content-Length"], str(len(self.bundle)))
        self.assertIn("attachment", headers["Content-Disposition"])
        cookie = headers["Set-Cookie"]
        for flag in ("Secure", "HttpOnly", "SameSite=Lax", "Path=/LongRun/"):
            self.assertIn(flag, cookie)
        browser = cookie.split(";")[0]
        code, headers, data = await self.request(headers=["Cookie: other=abc; " + browser + "; next=123"])
        self.assertEqual((code, data), (200, self.bundle))
        self.assertNotIn("Set-Cookie", headers)
        await self.request()
        summary = self.market.metrics()
        self.assertTrue(summary["downloadsEnabled"])
        self.assertEqual(summary["distribution"]["download"], dict(total=3, unique=2))
        self.assertEqual(summary["rows"][0]["unique"], 2)
        self.assertNotIn(browser.split("=")[1].encode(), self.db.read_bytes())

    async def test_skip_head_missing_private_prefetch_and_updates(self):
        await self.start()
        status, headers, body = await self.request(method="HEAD")
        self.assertEqual((status, body), (200, b""))
        self.assertNotIn("Set-Cookie", headers)
        self.assertEqual(int(headers["Content-Length"]), len(self.bundle))
        for extra in ("DNT: 1", "Sec-GPC: 1", "Sec-Purpose: prefetch"):
            code, headers, data = await self.request(headers=[extra])
            self.assertEqual((code, data), (200, self.bundle))
            self.assertNotIn("Set-Cookie", headers)
        (self.root / "LongRun-1.0.0.dmg").symlink_to(self.archive)
        for path in ("/LongRun-0.2.62.dmg", "/LongRun/LongRun-0.2.62.dmg/", "/LongRun/LongRun-0.1.0.dmg",
                     "/LongRun/LongRun-1.0.0.dmg", "/LongRun/updates/LongRun-0.2.62.dmg",
                     "/LongRun/../LongRun-0.2.62.dmg", "/LongRun/SHA256SUMS"):
            self.assertEqual((await self.request(path))[0], 404)
        self.market.downloads = None
        self.assertEqual((await self.request())[0], 404)
        self.assertFalse(self.market.metrics()["downloadsEnabled"])
        self.assertEqual(self.market.metrics()["rows"], [])

    def test_existing_usage_and_download_history_survive_configuration_changes(self):
        today = datetime.now(timezone.utc).date().isoformat()
        with closing(sqlite3.connect(self.db)) as db, db:
            db.execute("""CREATE TABLE counts (
                day TEXT, event TEXT, app TEXT, skin TEXT, version INTEGER, total INTEGER,
                PRIMARY KEY(day,event,app,skin,version))""")
            db.execute("INSERT INTO counts VALUES(?, 'launch', '0.2.61', '', 0, 12)", (today,))
        self.market.metrics(encode(dict(event="launch", app="0.2.61")))
        distribution.delivered(self.db, "0.2.62", "a"*32, 0, 100, 100)
        self.market.downloads = str(self.root / "not-mounted")
        report = self.market.metrics()
        self.assertFalse(report["downloadsEnabled"])
        self.assertEqual(report["distribution"]["download"], dict(total=1, unique=1))
        self.assertEqual(report["rows"][0], dict(
            day=today, event="launch", app="0.2.61", skin="", version=0, total=13))

    async def test_retry_ranges_are_merged_and_incomplete_requests_do_not_count(self):
        await self.start()
        code, headers, body = await self.request(headers=["Range: bytes=0-199"])
        self.assertEqual((code, body), (206, self.bundle[:200]))
        self.assertEqual(headers["Content-Range"], f"bytes 0-199/{len(self.bundle)}")
        browser = "Cookie: " + headers["Set-Cookie"].split(";")[0]
        for span, expected in (("0-199", 206), ("300-320", 206), ("-40", 206), ("9999999-", 416)):
            self.assertEqual((await self.request(headers=[browser, "Range: bytes=" + span]))[0], expected)
        self.assertEqual(self.market.metrics()["rows"], [])
        code, _, body = await self.request(headers=[browser, "Range: bytes=199-"])
        self.assertEqual((code, body), (206, self.bundle[199:]))
        self.assertEqual(self.market.metrics()["distribution"]["download"], dict(total=1, unique=1))
        self.assertEqual((await self.request(headers=[browser]))[0], 200)
        self.assertEqual(self.market.metrics()["distribution"]["download"], dict(total=2, unique=1))

    async def test_interrupted_transfer_and_statistics_outage(self):
        await self.start()
        with patch.object(asyncio.get_running_loop(), "sendfile", side_effect=ConnectionResetError):
            self.assertEqual((await self.request())[2], b"")
        self.assertEqual(self.market.metrics()["rows"], [])
        with patch.object(distribution, "delivered", side_effect=sqlite3.OperationalError):
            code, _, body = await self.request()
            self.assertEqual((code, body), (200, self.bundle))

    async def test_reports_and_filters_are_scoped(self):
        await self.start()
        events = self.service + "events"
        for row in (installation(), installation(), installation("b"), installation("c", "d", "unknown")):
            self.assertEqual((await self.request(events, "POST", report=row))[0], 200)
        for bad in (dict(event="download"), dict(source="elsewhere"), dict(app="dev"), dict(client="x"),
                    dict(receipt="id"), dict(url="private"), dict(total=20), dict(account="account"), dict(skin="A")):
            self.assertEqual((await self.request(events, "POST", report={**installation(), **bad}))[0], 400)
        route = self.service + "metrics?app=0.2.62"
        self.market.agent_tokens["skins"] = "different-scope"
        for header in ([], ["Authorization: Bearer different-scope"]):
            self.assertEqual((await self.request(route, headers=header))[0], 401)
        admin = ["Authorization: Bearer local-admin"]
        code, _, body = await self.request(route, headers=admin)
        self.assertEqual(code, 200)
        for key in (b'"receipt"', b'"client"', b'"visitor"', b"c"*32):
            self.assertNotIn(key, body)
        self.assertNotIn(b"c"*32, self.db.read_bytes())
        counts = json.loads(body)["distribution"]
        self.assertEqual(counts["site_install"], dict(total=2, unique=1))
        self.assertEqual(counts["all_installs"], dict(total=3, unique=2))
        for query in ("&foo=1", "&app=0.2.62", "&from=no", "&from=2026-01-01&to=2025-01-01"):
            self.assertEqual((await self.request(route + query, headers=admin))[0], 400)

    def test_range_uniques_not_sum_of_daily_or_version_counts(self):
        today = datetime.now(timezone.utc).date()
        previous = (today - timedelta(days=1)).isoformat()
        for row in [installation(), installation("b", app="0.2.63"), installation("d", "e", "other")]:
            self.market.metrics(encode(row))
        distribution.delivered(self.db, "0.2.62", "a"*32, 0, 100, 100)
        distribution.delivered(self.db, "0.2.63", "a"*32, 0, 100, 100)
        with closing(sqlite3.connect(self.db)) as db, db:
            db.execute("UPDATE distribution SET day=? WHERE app='0.2.62'", (previous,))
            db.execute("INSERT INTO distribution VALUES('2000-01-01','download','0.1.0','x','y')")
            db.execute("INSERT INTO partial_downloads VALUES('z','0.2.62',0,'[]')")
        result = self.market.metrics(query=f"from={previous}&to={today}")
        self.assertEqual(result["distribution"]["all_installs"], dict(total=3, unique=2))
        self.assertEqual(result["distribution"]["site_install"], dict(total=2, unique=1))
        self.assertEqual(result["distribution"]["download"], dict(total=2, unique=1))
        self.assertEqual(len(result["rows"]), 5)
        self.assertEqual(set(result["apps"]), {"0.2.62", "0.2.63"})
        self.assertEqual(self.market.metrics(query=f"to={previous}")["distribution"]["download"], dict(total=1, unique=1))
        self.assertEqual(self.market.metrics(query="app=0.2.63")["distribution"]["site_install"], dict(total=1, unique=1))
        with closing(sqlite3.connect(self.db)) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM partial_downloads").fetchone()[0], 0)
            self.assertEqual(db.execute("SELECT count(*) FROM distribution").fetchone()[0], 5)
