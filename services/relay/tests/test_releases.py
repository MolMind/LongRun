import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from releases import Conflict, Releases, publish, verify
from skins import Skins


class ReleasesTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.key = Ed25519PrivateKey.generate()
        self.pub = base64.b64encode(self.key.public_key().public_bytes_raw())
        self.queue = Releases(root / "queue")
        self.updates, self.site = root / "updates", root / "site"
        self.updates.mkdir()
        self.site.mkdir()
        for name in ("index.html", "zh.html"):
            (self.site / name).write_text('LongRun 0.2.61 ' + 'LongRun-0.2.61.dmg ' * 2)
        (self.site / "SHA256SUMS").write_text("old\n")
        self.base = dict(version="0.2.61", build=61, floor=61, force=False, minimumBuild=61,
                         revision=1, bytes=512, sha256="a" * 64)
        self.queue.save(dict(current=self.base, history=[self.base]))
        self.latest = self.updates / "latest.json"
        self.latest.write_text(json.dumps(self.envelope(self.base)))
        self.blob = b"X" * 1234 + b"koly" + bytes(508)
        self.request = dict(action="release", version="0.2.62", build=62, minimumBuild=61, force=False,
                            base=1, sha256=hashlib.sha256(self.blob).hexdigest())

    def envelope(self, job):
        raw = json.dumps({k: job[k] for k in ("version", "build", "bytes", "sha256", "revision", "minimumBuild")}).encode()
        return dict(payload=base64.b64encode(raw).decode(), signature=base64.b64encode(self.key.sign(raw)).decode())

    async def upload(self):
        reader = asyncio.StreamReader()
        reader.feed_data(self.blob)
        return await self.queue.handle("POST", "/releases/upload", len(self.blob), reader, "agent")

    async def test_release_policy_and_website(self):
        await self.upload()
        job = self.queue.change(self.request, "agent")["pending"]
        self.assertEqual(job["minimumBuild"], 61)
        with self.assertRaises(Conflict):
            self.queue.change(self.request, "admin")
        with self.assertRaises(ValueError):
            publish(self.queue, self.updates, self.site, self.envelope(dict(job, minimumBuild=62)), self.pub)
        publish(self.queue, self.updates, self.site, self.envelope(job), self.pub)
        self.assertEqual((self.site / "LongRun-0.2.62.dmg").read_bytes(), self.blob)
        for name in ("index.html", "zh.html"):
            self.assertEqual((self.site / name).read_text().count("LongRun-0.2.62.dmg"), 2)
        self.assertIn(job["sha256"], (self.site / "SHA256SUMS").read_text())
        for force, minimum in [(True, 62), (False, 61)]:
            row = self.queue.change(dict(base=job["revision"], action="policy", force=force,
                                         minimumBuild=61), "admin")["pending"]
            publish(self.queue, self.updates, self.site, self.envelope(row), self.pub)
            self.assertEqual(verify(json.loads(self.latest.read_text()), self.pub)["minimumBuild"], minimum)
            job = row
        self.assertEqual(len(self.queue.status()["history"]), 4)
        with self.assertRaises(Conflict):
            self.queue.change(self.request, "agent")

    async def test_invalid_package_cancel_and_stale_signature(self):
        await self.upload()
        for change in (dict(minimumBuild=63), dict(build=61), dict(version="../x"), dict(sha256="0"*64)):
            with self.assertRaises(ValueError):
                self.queue.change({**self.request, **change}, "admin")
        job = self.queue.change(self.request, "admin")["pending"]
        self.queue.change(dict(action="cancel", revision=job["revision"], base=1), "admin")
        with self.assertRaises(KeyError):
            publish(self.queue, self.updates, self.site, self.envelope(job), self.pub)
        job = self.queue.change(self.request, "admin")["pending"]
        (self.queue.root / "draft.dmg").write_bytes(b"changed")
        with self.assertRaises(ValueError):
            publish(self.queue, self.updates, self.site, self.envelope(job), self.pub)
        self.assertEqual(verify(json.loads(self.latest.read_text()), self.pub)["build"], 61)

    async def test_scoped_agent_access(self):
        with patch.dict(os.environ, LONGRUN_AGENT_RELEASES="release", LONGRUN_AGENT_SKINS="skin"):
            market = Skins(self.queue.root / "skins", self.key, "human")
        market.releases = self.queue
        for token, path, code in [
            ("release", "/manage", 401), ("skin", "/releases", 401),
            ("release", "/releases", 200), ("skin", "/manage", 200),
            ("human", "/releases", 200), ("", "/releases", 401), ("skin", "/metrics", 401)
        ]:
            class Writer:
                result = b""

                def write(self, value):
                    self.result += value

                async def drain(self):
                    pass
            writer = Writer()
            await market.handle("GET", path, {"authorization": "Bearer " + token}, 0, asyncio.StreamReader(), writer)
            self.assertTrue(writer.result.startswith(f"HTTP/1.1 {code} ".encode()), (path,token,writer.result[:40]))
