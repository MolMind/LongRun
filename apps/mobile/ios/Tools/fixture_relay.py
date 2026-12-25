#!/usr/bin/env python3
"""Loopback-only iOS integration fixture, never a Codex client or deployable relay.

Creates its own transient CA and three fictional Macs. The test driver installs
that CA in a disposable simulator only. No profile, session, or account is read.
"""
import argparse
import asyncio
import base64
import datetime as dt
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import secrets
import ssl
import uuid

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519, x25519
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed


def utc():
    return dt.datetime.now(dt.timezone.utc)


def stamp(offset=0):
    return (utc() + dt.timedelta(seconds=offset)).strftime("%Y-%m-%dT%H:%M:%SZ")


def tls(work):
    """No key or test CA is included in the app. Keep the CA private key in memory."""
    def name(value):
        return x509.Name([x509.NameAttribute(x509.oid.NameOID.COMMON_NAME, value)])

    def basic(subject, issuer, key, ca):
        return (x509.CertificateBuilder()
                .subject_name(subject).issuer_name(issuer).public_key(key.public_key())
                .serial_number(x509.random_serial_number())
                .not_valid_before(utc() - dt.timedelta(minutes=5))
                .not_valid_after(utc() + dt.timedelta(hours=4))
                .add_extension(x509.BasicConstraints(ca=ca, path_length=0 if ca else None), True)
                .add_extension(x509.KeyUsage(True, False, False, False, False, ca, ca, False, False), True))

    root_key = ec.generate_private_key(ec.SECP256R1())
    root_id = name("LongRun disposable simulator " + secrets.token_hex(6))
    root = basic(root_id, root_id, root_key, True).sign(root_key, hashes.SHA256())
    (work / "root.cer").write_bytes(root.public_bytes(serialization.Encoding.DER))
    key = ec.generate_private_key(ec.SECP256R1())
    addresses = [x509.DNSName("localhost"), x509.IPAddress(ipaddress.ip_address("127.0.0.1"))]
    cert = (basic(name("localhost"), root_id, key, False)
            .add_extension(x509.SubjectAlternativeName(addresses), critical=False)
            .add_extension(x509.ExtendedKeyUsage([x509.oid.ExtendedKeyUsageOID.SERVER_AUTH]), False)
            .sign(root_key, hashes.SHA256()))
    pem = work / "test.pem"
    pem.write_bytes(cert.public_bytes(serialization.Encoding.PEM) + key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
    ssl_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ssl_context.load_cert_chain(pem)
    pem.unlink()
    return ssl_context


def raw(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()


def b64(value):
    return base64.urlsafe_b64encode(value).decode().rstrip("=")


def unb64(value):
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


def digest(value):
    return b64(hashlib.sha256(value).digest())


def log(event):
    print(event, flush=True)


def verified(frame, public_key):
    unsigned = dict(frame)
    signature = unb64(unsigned.pop("signature"))
    key = ed25519.Ed25519PublicKey.from_public_bytes(unb64(public_key))
    key.verify(signature, raw(unsigned))
    assert frame["protocol"] == frame["schemaVersion"] == 1
    assert frame["expiresAt"] > stamp() and frame["sentAt"] <= stamp(30)
    assert frame["tenantId"] == "fixture"


def encode(kind, sender, recipient, payload, **props):
    frame = dict(protocol=1, schemaVersion=1, messageId=str(uuid.uuid4()), type=kind,
                 tenantId="fixture", sourceDeviceId=sender, targetDeviceId=recipient,
                 connectionGeneration=0, sequence=0, sentAt=stamp(), expiresAt=stamp(30), payload=payload)
    frame.update(props)
    return frame


class Host:
    def __init__(self, code, device, scenario):
        self.code, self.device, self.scenario = code, device, scenario
        self.signing = ed25519.Ed25519PrivateKey.generate()
        self.agreement = x25519.X25519PrivateKey.generate()
        self.version = 1
        self.generation = 0
        self.grant = None
        self.revoked = False
        self.sent_gap = False
        self.operations = set()
        self.pools = [dict(poolId="p", name="测试池")]
        self.accounts = [dict(accountRecordId="a", displayName="test@example.com", planType="Plus",
                              localAuthorization="verified", poolId="p", quota=73)]
        self.session = dict(sessionId="landing", title="Landing page QA", state="waitingForDecision",
                            quota=64, sourceRevision=1, controls=[], pendingDecision=dict(
                                requestId="review", turnId="turn", revision=1, kind="question", text="选择导航布局",
                                questions=[dict(id="q1", text="选择导航布局", options=["侧边栏", "顶部"])],
                                actions=["answer"], expiresAt=stamp(900), scopes=["decision.submit"]))

    def invitation(self, address):
        return dict(inviteId=self.code, tenantId="fixture", deviceId=self.device,
                    displayName="测试 Mac · " + self.device, pairingVersion=1,
                    devicePublicKey=b64(self.signing.public_key().public_bytes_raw()),
                    agreementPublicKey=b64(self.agreement.public_key().public_bytes_raw()), relay=address,
                    scopes=["session.read", "decision.submit", "account.catalog", "pool.read", "pool.manage"],
                    expiresAt=stamp(-1 if self.scenario == "expired" else 240))

    @property
    def binding(self):
        scopes = "\n".join(sorted(self.grant["grantedScopes"])).encode()
        return dict(pairingId=self.grant["pairingId"], pairingVersion=1, revocationVersion=0,
                    scopeDigest=digest(scopes))

    def sign(self, frame):
        frame["signature"] = b64(self.signing.sign(raw(frame)))
        return raw(frame)

    async def pair(self, ws, lookup, address):
        source = lookup["sourceDeviceId"]
        if self.grant is not None:
            log("invite.duplicate")
            await ws.send(raw(encode("error", "relay", source, {"code": "conflict"})))
            return
        invite = self.invitation(address)
        await ws.send(self.sign(encode("pairing.invite.created", self.device, source, invite)))
        accept = json.loads(await ws.recv())
        request = accept["payload"]
        verified(accept, request["phonePublicKey"])
        phone = request["phoneDeviceId"]
        assert accept["sourceDeviceId"] == phone and accept["targetDeviceId"] == self.device
        assert accept["type"] == "pairing.invite.accept" and request["inviteId"] == self.code
        assert set(request["requestedScopes"]) <= set(invite["scopes"])
        assert len(unb64(request["nonce"])) == 32
        if self.scenario == "reject" or self.grant is not None:
            log("invite.rejected")
            await ws.send(raw(encode("error", "relay", phone, {"code": "rejected"})))
            return
        # Explicit fixture boundary. Only this simulated host approves scripted requests.
        self.grant = {k: invite[k] for k in ("tenantId", "deviceId", "inviteId", "devicePublicKey",
                                             "agreementPublicKey", "pairingVersion")}
        self.grant.update({k: request[k] for k in ("phonePublicKey", "phoneAgreementPublicKey", "phoneDeviceId", "nonce")})
        self.grant.update(pairingId="pair-" + self.device, revocationVersion=0, grantedScopes=request["requestedScopes"])
        bound = {"grant": self.grant, "bindingHash": digest(raw(self.grant))}
        await ws.send(self.sign(encode("pairing.bound", self.device, phone, bound, **self.binding)))
        log(self.device + ".bound")

    async def connect(self, ws, hello):
        phone = self.grant["phoneDeviceId"]
        last = 0

        def check(frame, expected_generation):
            nonlocal last
            verified(frame, self.grant["phonePublicKey"])
            assert frame["sourceDeviceId"] == phone and frame["sequence"] == last + 1
            assert frame["connectionGeneration"] == expected_generation
            assert all(frame[k] == v for k, v in self.binding.items())
            assert frame["targetDeviceId"] == ("relay" if frame["type"] in (
                "device.hello", "device.proof", "pairing.revoke") else self.device)
            last = frame["sequence"]

        check(hello, 0)
        assert hello["payload"]["publicKey"] == self.grant["phonePublicKey"]
        assert hello["payload"]["publicKeyFingerprint"] == digest(unb64(self.grant["phonePublicKey"]))
        if self.revoked:
            await ws.send(raw(encode("error", "relay", phone, {"code": "revoked"}, **self.binding)))
            return
        self.generation += 1
        gen = self.generation
        nonce = b64(secrets.token_bytes(32))
        params = dict(**self.binding, connectionGeneration=gen)
        client_nonce = hello["payload"]["clientNonce"]
        challenge = dict(clientNonce=client_nonce, nonce=nonce, algorithm="Ed25519")
        await ws.send(raw(encode("device.challenge", "relay", phone, challenge, **params)))
        proof = json.loads(await ws.recv())
        check(proof, gen)
        assert proof["type"] == "device.proof" and proof["payload"] == {"nonce": nonce, "clientNonce": client_nonce}
        features = hello["payload"]["capabilities"]
        await ws.send(raw(encode("device.accepted", "relay", phone, dict(nonce=nonce, capabilities=features), **params)))
        log(self.device + ".authenticated." + str(gen))
        sequence = 0

        async def emit(kind, data):
            nonlocal sequence
            sequence += 1
            await ws.send(self.sign(encode(kind, self.device, phone, data, sequence=sequence, **params)))

        scopes = self.grant["grantedScopes"]

        async def snapshot(applied=None):
            body = dict(deviceId=self.device, snapshotVersion=self.version, lastSyncedAt=stamp(),
                        instances=[dict(codexInstanceId="main", displayName="Codex · 主窗口", sessions=[self.session])],
                        accounts=[], pools=[])
            if "account.catalog" in scopes:
                body["accounts"] = [dict(a) for a in self.accounts]
                if "pool.read" not in scopes:
                    for account in body["accounts"]:
                        account.pop("poolId", None)
            if "pool.read" in scopes:
                body["pools"] = self.pools
            if applied:
                body["appliedOperationId"] = applied
            await emit("session.snapshot", body)
            log(self.device + ".snapshot." + str(self.version))

        while self.generation == gen and not self.revoked:
            try:
                frame = json.loads(await asyncio.wait_for(ws.recv(), 10))
            except asyncio.TimeoutError:
                await emit("host.status", dict(online=True, snapshotVersion=self.version))
                continue
            check(frame, gen)
            kind, data = frame["type"], frame["payload"]
            if kind == "sync.request":
                assert data["deviceId"] == self.device and data["full"]
                if self.scenario == "gap" and self.sent_gap and self.version == 1:
                    assert data["lastSnapshotVersion"] == 1
                    self.version = 3
                    log("gap.resynced")
                await snapshot()
                if self.scenario == "gap" and not self.sent_gap:
                    self.sent_gap = True
                    await emit("session.event", dict(deviceId=self.device, eventId="missing", eventType="stateChanged", codexInstanceId="main",
                               sessionId="landing", baseSnapshotVersion=9, nextSnapshotVersion=10,
                               lastSyncedAt=stamp(), session=dict(self.session, sourceRevision=10, state="completed")))
            elif kind == "pool.update":
                assert "pool.manage" in scopes and data["deviceId"] == self.device
                assert data["expectedVersion"] == self.version and data["accountIds"] == ["a"]
                assert data["pairingId"] == self.grant["pairingId"]
                self.pools.append(dict(poolId="qa", name=data["name"]))
                self.accounts[0]["poolId"] = "qa"
                self.version += 1
                await snapshot(data["operationId"])
                log("pool.confirmed")
            elif kind == "decision.submit":
                assert "decision.submit" in scopes
                assert data["sourceDeviceId"] == phone and data["targetDeviceId"] == self.device
                assert data["sessionId"] == "landing" and data["codexInstanceId"] == "main"
                assert data["requestId"] == "review" and data["turnId"] == "turn"
                assert data["expectedRevision"] == 1 and data["clientConnectionGeneration"] == gen
                assert data["clientSnapshotVersion"] == self.version and data["action"] == "answer"
                assert data["normalizedAnswer"] == {"answers": [{"questionId": "q1", "value": "侧边栏"}]}
                op = data["operationId"]
                assert not self.operations, "duplicate operation"
                self.operations.add(op)
                log(self.device + ".submit")
                common = dict(operationId=op, requestId="review", turnId="turn")
                for i, stage in enumerate(["relayed", "hostReceived", "validated", "codexAccepted", "observed"], 1):
                    receipt = dict(**common, sourceDeviceId=self.device, codexInstanceId="main", sessionId="landing",
                                   receiptVersion=i, state=stage, updatedAt=stamp())
                    if stage == "observed":
                        if self.scenario == "disconnect":
                            log("accepted.disconnected")
                            await ws.close()
                            return
                        self.session = dict(sessionId="landing", title="Landing page QA", state="running",
                                            sourceRevision=2, quota=61, controls=[])
                        self.version += 1
                        await emit("session.event", dict(**common, eventId="confirmed", eventType="requestResolved", deviceId=self.device,
                                   codexInstanceId="main", sessionId="landing", baseSnapshotVersion=self.version-1,
                                   nextSnapshotVersion=self.version, lastSyncedAt=stamp(), session=self.session))
                        receipt["observedEvidence"] = dict(**common, eventId="confirmed", eventType="requestResolved", sourceRevision=2)
                    await emit("decision.receipt", receipt)
                    await asyncio.sleep(0.12)
                log(self.device + ".observed")
            elif kind == "pairing.revoke":
                assert data["pairingId"] == self.grant["pairingId"]
                self.revoked = True
                await emit("pairing.revoked", dict(**data, revocationVersion=1, effectiveAt=stamp(), reason="requested"))
                log(self.device + ".revoked")
                return
            else:
                raise ValueError("Unexpected message type")


async def main(work):
    hosts = [Host("VERIFY", "studio", "gap"), Host("REVIEW", "home", "disconnect"),
             Host("EXPIRE", "expired", "expired"), Host("REJECT", "denied", "reject"),
             Host("MOBILE", "mobile", "normal")]
    context = tls(work)

    async def handle(ws):
        try:
            first = json.loads(await asyncio.wait_for(ws.recv(), 15))
            if first["type"] == "pairing.invite.lookup":
                host = next(h for h in hosts if h.code == first["payload"]["inviteId"])
                await host.pair(ws, first, address)
            else:
                assert first["type"] == "device.hello"
                host = next(h for h in hosts if h.grant and h.grant["pairingId"] == first["pairingId"])
                await host.connect(ws, first)
        except ConnectionClosed:
            pass
        except Exception as error:
            log("FAIL " + type(error).__name__)
            raise

    async with serve(handle, "127.0.0.1", 0, ssl=context, max_size=524288, compression=None) as server:
        port = server.sockets[0].getsockname()[1]
        address = "wss://127.0.0.1:" + str(port)
        (work / "port").write_text(str(port))
        log("ready")
        await server.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path)
    options = parser.parse_args()
    os.umask(0o077)
    asyncio.run(main(options.work))
