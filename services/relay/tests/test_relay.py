import asyncio
import hashlib
import json
import os
import sys
import tempfile
import unittest

import websockets
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

sys.path.insert(0, os.path.dirname(os.path.dirname(__file__)))
from server import Relay, Store, canonical, make_frame, b64url, iso, parse_frame, scope_digest


def keypair():
    key = Ed25519PrivateKey.generate()
    return key, b64url(key.public_key().public_bytes_raw())


def signed(frame, key):
    copy = dict(frame)
    copy.pop("signature", None)
    copy["signature"] = b64url(key.sign(canonical(copy)))
    return canonical(copy)


class RelayTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.relay = Relay(Store(self.dir.name + "/relay.sqlite3"), "ws://127.0.0.1/v1/ws", "test")
        self.server = await websockets.serve(self.relay.handler, "127.0.0.1", 0, max_size=512 * 1024, compression=None)
        self.port = self.server.sockets[0].getsockname()[1]
        self.tenant = "tenant-test"
        self.host_key, self.host_pub = keypair()
        self.phone_key, self.phone_pub = keypair()
        self.host_id, self.phone_id = "HOST-TEST", "PHONE-TEST"
        self.relay.store.register_host(self.tenant, self.host_id, self.host_pub, self.host_pub, "Test Mac")
        self.invite = self.relay.store.create_invite(self.tenant, self.host_id, self.host_pub, self.host_pub, "Test Mac", ["session.read", "decision.submit"])

    async def asyncTearDown(self):
        self.server.close(); await self.server.wait_closed()
        self.relay.store.db.close()
        self.dir.cleanup()

    async def test_invite_http_contract_for_swift(self):
        self.relay.public_url = "wss://relay.example.invalid/LongRun/v1/ws"
        ws_server, health = await self.relay.start("127.0.0.1", 0, 0, None)

        async def post(path, payload, token="test"):
            reader, writer = await asyncio.open_connection("127.0.0.1", health.sockets[0].getsockname()[1])
            body = canonical(payload)
            writer.write((f"POST /LongRun/v1/{path} HTTP/1.1\r\nHost: localhost\r\n"
                          f"Authorization: Bearer {token}\r\nContent-Length: {len(body)}\r\n\r\n").encode() + body)
            await writer.drain()
            header, body = (await reader.read()).split(b"\r\n\r\n", 1)
            writer.close()
            await writer.wait_closed()
            return int(header.split()[1]), json.loads(body)

        try:
            _, agreement = keypair()
            host = dict(tenantId=self.tenant, deviceId=self.host_id, publicKey=self.host_pub,
                        agreementPublicKey=agreement, displayName="测试 Mac")
            self.assertEqual((await post("hosts/register", host, "wrong"))[0], 401)
            self.assertEqual((await post("hosts/register", host))[0], 201)
            request = dict(tenantId=self.tenant, deviceId=self.host_id, publicKey=self.host_pub, scopes=["session.read"])
            self.assertEqual((await post("invites", request, "wrong"))[0], 401)
            status, invitation = await post("invites", request)
            self.assertEqual(status, 201)
            self.assertEqual(invitation, dict(
                tenantId=self.tenant, deviceId=self.host_id, devicePublicKey=self.host_pub,
                agreementPublicKey=agreement, displayName="测试 Mac", scopes=["session.read"],
                inviteId=invitation["inviteId"], expiresAt=invitation["expiresAt"],
                relay=self.relay.public_url, pairingVersion=1))
            self.assertRegex(invitation["expiresAt"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
        finally:
            ws_server.close()
            health.close()
            await ws_server.wait_closed()
            await health.wait_closed()

    def test_wire_expiry_and_unsigned_encoding(self):
        frame = make_frame("device.challenge", self.tenant, "relay", self.phone_id, {})
        self.assertNotIn("signature", frame)
        self.assertNotIn(".", frame["sentAt"])
        frame["expiresAt"] = iso(0)
        with self.assertRaises(ValueError):
            parse_frame(canonical(frame))

    async def test_pairing_lookup_accept_and_handshake(self):
        host = await websockets.connect(f"ws://127.0.0.1:{self.port}/v1/ws")
        phone_pair = await websockets.connect(f"ws://127.0.0.1:{self.port}/v1/ws")
        hello = make_frame("device.hello", self.tenant, self.host_id, "relay", {"deviceId": self.host_id, "publicKey": self.host_pub, "publicKeyFingerprint": "x", "lastRevocationVersion": 0, "capabilities": [], "clientNonce": "hostnonce"})
        await host.send(signed(hello, self.host_key)); challenge = json.loads(await host.recv())
        self.assertFalse(self.relay.peers)
        proof = make_frame("device.proof", self.tenant, self.host_id, "relay", {"nonce": challenge["payload"]["nonce"], "clientNonce": "hostnonce"}, generation=challenge["connectionGeneration"])
        await host.send(signed(proof, self.host_key)); await host.recv()
        lookup = make_frame("pairing.invite.lookup", "unbound", self.phone_id, "relay", {"inviteId": self.invite["invite_id"]})
        await phone_pair.send(canonical(lookup))
        received = json.loads(await host.recv())
        self.assertEqual(received["type"], "pairing.invite.lookup")
        invitation = self.relay.invitation(self.invite)
        offered = make_frame("pairing.invite.created", self.tenant, self.host_id, self.phone_id, invitation)
        await host.send(signed(offered, self.host_key))
        self.assertEqual(json.loads(await phone_pair.recv())["type"], "pairing.invite.created")
        accept_payload = {"inviteId": self.invite["invite_id"], "phoneDeviceId": self.phone_id, "phonePublicKey": self.phone_pub, "phoneAgreementPublicKey": self.phone_pub, "displayName": "iPhone", "nonce": "phone-nonce", "requestedScopes": ["session.read"]}
        accept = make_frame("pairing.invite.accept", self.tenant, self.phone_id, self.host_id, accept_payload, pairing_version=1)
        wrong = dict(accept, payload=dict(accept_payload, requestedScopes=["session.read", "pool.manage"]))
        await phone_pair.send(signed(wrong, self.phone_key))
        self.assertEqual(json.loads(await phone_pair.recv())["payload"]["code"], "rejected")
        await phone_pair.send(signed(accept, self.phone_key))
        request = json.loads(await host.recv())
        self.assertEqual(request["type"], "pairing.invite.accept")
        grant = {"tenantId": self.tenant, "pairingId": "PAIRING-TEST", "pairingVersion": 1, "revocationVersion": 0, "inviteId": self.invite["invite_id"], "deviceId": self.host_id, "devicePublicKey": self.host_pub, "agreementPublicKey": self.host_pub, "phoneDeviceId": self.phone_id, "phonePublicKey": self.phone_pub, "phoneAgreementPublicKey": self.phone_pub, "nonce": "phone-nonce", "grantedScopes": ["session.read"]}
        bound = make_frame("pairing.bound", self.tenant, self.host_id, self.phone_id, {"grant": grant, "bindingHash": b64url(hashlib.sha256(canonical(grant)).digest())})
        await host.send(signed(bound, self.host_key))
        bound_received = json.loads(await phone_pair.recv())
        self.assertEqual(bound_received["type"], "pairing.bound")
        pairing_id = bound_received["payload"]["grant"]["pairingId"]
        await phone_pair.close()
        phone = await websockets.connect(f"ws://127.0.0.1:{self.port}/v1/ws")
        hello = make_frame("device.hello", self.tenant, self.phone_id, "relay", {"deviceId": self.phone_id, "publicKey": self.phone_pub, "publicKeyFingerprint": "x", "lastRevocationVersion": 0, "capabilities": ["snapshot.v1"], "clientNonce": "phonehello"}, pairing_id=pairing_id, pairing_version=1, revocation_version=0, scope_digest="not-used")
        await phone.send(signed(hello, self.phone_key))
        challenge = json.loads(await phone.recv())
        self.assertEqual(challenge["type"], "device.challenge")
        proof = make_frame("device.proof", self.tenant, self.phone_id, "relay", {"nonce": challenge["payload"]["nonce"], "clientNonce": "phonehello"}, pairing_id=pairing_id, pairing_version=1, revocation_version=0, scope_digest=challenge.get("scopeDigest"), generation=challenge["connectionGeneration"])
        await phone.send(signed(proof, self.phone_key))
        self.assertEqual(json.loads(await phone.recv())["type"], "device.accepted")
        scope_digest = challenge["scopeDigest"]
        sync = make_frame(
            "sync.request", self.tenant, self.phone_id, self.host_id,
            {"deviceId": self.host_id, "lastSnapshotVersion": 0, "lastSequence": 0, "lastConnectionGeneration": 0, "full": True},
            pairing_id=pairing_id, pairing_version=1, revocation_version=0,
            scope_digest=scope_digest, generation=challenge["connectionGeneration"], sequence=1)
        await phone.send(signed(sync, self.phone_key))
        forwarded = json.loads(await host.recv())
        self.assertEqual(forwarded["type"], "sync.request")
        snapshot = make_frame(
            "session.snapshot", self.tenant, self.host_id, self.phone_id,
            {"deviceId": self.host_id, "snapshotVersion": 1, "lastSyncedAt": "2099-01-01T00:00:00Z", "instances": [], "accounts": [], "pools": [], "appliedOperationId": None},
            pairing_id=pairing_id, pairing_version=1, revocation_version=0,
            scope_digest=scope_digest, generation=challenge["connectionGeneration"], sequence=1)
        await host.send(signed(snapshot, self.host_key))
        self.assertEqual(json.loads(await phone.recv())["type"], "session.snapshot")
        revoke = make_frame("pairing.revoke", self.tenant, self.phone_id, "relay", {"pairingId": pairing_id},
                            pairing_id=pairing_id, pairing_version=1, revocation_version=0, scope_digest=scope_digest,
                            generation=challenge["connectionGeneration"], sequence=2)
        await phone.send(signed(revoke, self.phone_key))
        for ws in [phone, host]:
            revoked = json.loads(await ws.recv())
            self.assertEqual(revoked["type"], "pairing.revoked")
            self.assertEqual(revoked["revocationVersion"], 1)
        self.assertIsNone(self.relay.store.binding(pairing_id, self.tenant))
        await phone.send(signed(sync, self.phone_key))
        with self.assertRaises(websockets.exceptions.ConnectionClosedError):
            await phone.recv()
        await host.close()

    async def authenticated(self, device, key, public, route=None):
        ws = await websockets.connect(f"ws://127.0.0.1:{self.port}/LongRun/v1/ws")
        nonce = "nonce-" + device
        hello = make_frame("device.hello", self.tenant, device, "relay",
                           {"deviceId": device, "publicKey": public, "clientNonce": nonce, "lastRevocationVersion": 0},
                           **(route or {}))
        await ws.send(signed(hello, key))
        reply = json.loads(await asyncio.wait_for(ws.recv(), 3))
        if reply["type"] == "error":
            await ws.close()
            return None, reply
        proof = make_frame("device.proof", self.tenant, device, "relay",
                           {"nonce": reply["payload"]["nonce"], "clientNonce": nonce},
                           generation=reply["connectionGeneration"], **(route or {}))
        await ws.send(signed(proof, key))
        return ws, json.loads(await asyncio.wait_for(ws.recv(), 3))

    def paired(self, phone, public):
        scopes = ["session.read", "account.catalog", "account.manage", "pool.read", "pool.manage", "session.control"]
        invite = self.relay.store.create_invite(self.tenant, self.host_id, self.host_pub, self.host_pub, "Test Mac", scopes)
        row = self.relay.store.create_pairing(invite, {"phoneDeviceId": phone, "phonePublicKey": public,
                                                     "phoneAgreementPublicKey": public}, scopes)
        return dict(pairing_id=row["pairing_id"], pairing_version=1, revocation_version=0, scope_digest=scope_digest(scopes))

    async def test_host_revokes_only_chosen_phone_and_offline_phone_cannot_return(self):
        route = self.paired(self.phone_id, self.phone_pub)
        other_key, other_pub = keypair()
        other_route = self.paired("PHONE-OTHER", other_pub)
        host, ready = await self.authenticated(self.host_id, self.host_key, self.host_pub)
        phone, session = await self.authenticated(self.phone_id, self.phone_key, self.phone_pub, route)
        other, second = await self.authenticated("PHONE-OTHER", other_key, other_pub, other_route)
        self.assertIn("account.manage.v1", session["payload"]["capabilities"])
        for kind in ["pairing.revoke", "pairing.check", "pairing.revoke"]:
            revoke = make_frame(kind, self.tenant, self.host_id, "relay", {"pairingId": route["pairing_id"]},
                                generation=ready["connectionGeneration"], **route)
            await host.send(signed(revoke, self.host_key))
            for ws in [phone, host]:
                notice = json.loads(await asyncio.wait_for(ws.recv(), 3))
                self.assertEqual(notice["type"], "pairing.revoked")
                self.assertEqual(notice["revocationVersion"], 1)
                self.assertEqual(notice["pairingId"], route["pairing_id"])
        await phone.close()
        self.assertIsNone(self.relay.store.binding(route["pairing_id"], self.tenant))
        _, denial = await self.authenticated(self.phone_id, self.phone_key, self.phone_pub, route)
        self.assertEqual(denial["payload"]["code"], "revoked")
        self.assertEqual(denial["revocationVersion"], 1)
        for seq in (1, 2, 3):
            kind = "catalog.update" if seq <= 2 else "sync.request"
            payload = {"sealed": "ciphertext", "operationId": "once"} if seq <= 2 else {"sealed": "sync"}
            edit = make_frame(kind, self.tenant, "PHONE-OTHER", self.host_id, payload,
                              generation=second["connectionGeneration"], sequence=seq, **other_route)
            await other.send(signed(edit, other_key))
        for expected in ["catalog.update", "sync.request"]:
            event = json.loads(await asyncio.wait_for(host.recv(), 3))
            self.assertEqual(event["type"], expected)
            self.assertEqual(event["pairingId"], other_route["pairing_id"])
        await other.close()
        offline = json.loads(await asyncio.wait_for(host.recv(), 3))
        self.assertEqual(offline["type"], "device.offline")
        self.assertEqual(offline["connectionGeneration"], second["connectionGeneration"])
        self.assertIsNotNone(self.relay.store.binding(other_route["pairing_id"], self.tenant))
        await host.close()

    async def test_managed_route_requires_sealed_payload_and_host_ownership(self):
        route = self.paired(self.phone_id, self.phone_pub)
        host, _ = await self.authenticated(self.host_id, self.host_key, self.host_pub)
        phone, session = await self.authenticated(self.phone_id, self.phone_key, self.phone_pub, route)
        command = make_frame("decision.submit", self.tenant, self.phone_id, self.host_id,
                             {"operationId": "edit", "message": "plaintext"},
                             generation=session["connectionGeneration"], sequence=1, **route)
        await phone.send(signed(command, self.phone_key))
        with self.assertRaises(websockets.exceptions.ConnectionClosedError):
            await asyncio.wait_for(phone.recv(), 3)
        self.assertEqual(json.loads(await asyncio.wait_for(host.recv(), 3))["type"], "device.offline")
        key, public = keypair()
        self.relay.store.register_host(self.tenant, "other-mac", public, public, "Other")
        stranger, challenge = await self.authenticated("other-mac", key, public)
        revoke = make_frame("pairing.revoke", self.tenant, "other-mac", "relay", {"pairingId": route["pairing_id"]},
                            generation=challenge["connectionGeneration"], **route)
        await stranger.send(signed(revoke, key))
        with self.assertRaises(websockets.exceptions.ConnectionClosedError):
            await asyncio.wait_for(stranger.recv(), 3)
        self.assertIsNotNone(self.relay.store.binding(route["pairing_id"], self.tenant))
        await host.close()

    async def test_connection_generation_survives_store_reload(self):
        first = self.relay.store.next_generation(self.tenant, self.host_id)
        reloaded = Store(self.dir.name + "/relay.sqlite3")
        second = reloaded.next_generation(self.tenant, self.host_id)
        self.assertEqual(first + 1, second)

    async def test_prefixed_status_and_health(self):
        ws_server, health_server = await self.relay.start("127.0.0.1", 0, 0, None)
        health_port = health_server.sockets[0].getsockname()[1]
        try:
            reader, writer = await asyncio.open_connection("127.0.0.1", health_port)
            writer.write(b"GET /LongRun/ HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            await writer.drain()
            response = await reader.read()
            writer.close(); await writer.wait_closed()
            self.assertIn(b"HTTP/1.1 200 OK", response)
            self.assertIn(b"LongRun Relay", response)

            reader, writer = await asyncio.open_connection("127.0.0.1", health_port)
            writer.write(b"GET /LongRun/healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            await writer.drain()
            response = await reader.read()
            writer.close(); await writer.wait_closed()
            self.assertIn(b"HTTP/1.1 200 OK", response)
            self.assertIn(b'"service":"longrun-relay"', response)
        finally:
            ws_server.close(); health_server.close()
            await ws_server.wait_closed(); await health_server.wait_closed()


if __name__ == "__main__": unittest.main()
