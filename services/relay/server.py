#!/usr/bin/env python3
"""LongRun Relay v1.

The service is intentionally small and explicit. It authenticates the two
ends, routes only live frames, and keeps durable metadata needed for revocation
and reconnects. It never becomes an offline command queue.
"""
from __future__ import annotations

import argparse
import asyncio
import base64
import hashlib
import html
import json
import os
import secrets
import sqlite3
import ssl
import time
import uuid
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
from websockets.exceptions import ConnectionClosed
from websockets.legacy.server import WebSocketServerProtocol, serve

MAX_FRAME = 512 * 1024
WIRE_VERSION = 1


def now() -> float:
    return time.time()


def iso(value: float | None = None) -> str:
    # Swift's v1 wire format signs whole UTC seconds. A fractional timestamp
    # or a null optional would not round-trip through the iPhone decoder.
    return datetime.fromtimestamp(now() if value is None else value, timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).decode().rstrip("=")


def unb64(value: str) -> bytes:
    if not isinstance(value, str) or not value or any(ch not in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_" for ch in value):
        raise ValueError("invalid base64url")
    return base64.urlsafe_b64decode(value + "=" * ((4 - len(value) % 4) % 4))


def canonical(value: dict[str, Any]) -> bytes:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), sort_keys=True).encode()


def valid_id(value: Any) -> bool:
    # `relay` and `unbound` are protocol route sentinels. Device and invite
    # identifiers are still checked for their own shape at their call sites.
    return isinstance(value, str) and 1 <= len(value) <= 128 and value.isascii() and all(ch.isalnum() or ch in "._-:" for ch in value)


def parse_frame(data: bytes) -> dict[str, Any]:
    if len(data) > MAX_FRAME:
        raise ValueError("frame too large")
    frame = json.loads(data.decode())
    if not isinstance(frame, dict) or canonical(frame) != data:
        raise ValueError("noncanonical frame")
    if frame.get("protocol") != WIRE_VERSION or frame.get("schemaVersion") != 1:
        raise ValueError("unsupported protocol")
    for key in ("type", "messageId", "tenantId", "sourceDeviceId", "targetDeviceId", "payload"):
        if key not in frame:
            raise ValueError("missing field")
    if not all(valid_id(frame[key]) for key in ("messageId", "tenantId", "sourceDeviceId", "targetDeviceId")):
        raise ValueError("invalid route")
    if not isinstance(frame["payload"], dict):
        raise ValueError("invalid payload")
    sent, expires = (datetime.fromisoformat(frame[k].replace("Z", "+00:00")).timestamp()
                     for k in ("sentAt", "expiresAt"))
    stamp = now()
    if sent > stamp + 30 or not stamp < expires <= stamp + 60 or not 0 < expires - sent <= 60:
        raise ValueError("invalid lifetime")
    return frame


def verify(frame: dict[str, Any], public_key: str) -> None:
    signature = frame.get("signature")
    if not isinstance(signature, str):
        raise ValueError("missing signature")
    copy = dict(frame)
    copy.pop("signature", None)
    Ed25519PublicKey.from_public_bytes(unb64(public_key)).verify(unb64(signature), canonical(copy))


def make_frame(kind: str, tenant: str, source: str, target: str, payload: dict[str, Any], *, pairing_id: str | None = None,
               pairing_version: int | None = None, revocation_version: int | None = None, scope_digest: str | None = None,
               generation: int = 0, sequence: int = 0) -> dict[str, Any]:
    stamp = iso()
    result: dict[str, Any] = {
        "protocol": 1, "schemaVersion": 1, "type": kind, "messageId": str(uuid.uuid4()).upper(),
        "tenantId": tenant, "sourceDeviceId": source, "targetDeviceId": target,
        "connectionGeneration": generation, "sequence": sequence, "sentAt": stamp,
        "expiresAt": iso(now() + 30), "payload": payload,
    }
    if pairing_id is not None: result["pairingId"] = pairing_id
    if pairing_version is not None: result["pairingVersion"] = pairing_version
    if revocation_version is not None: result["revocationVersion"] = revocation_version
    if scope_digest is not None: result["scopeDigest"] = scope_digest
    return result


class Store:
    def __init__(self, filename: str):
        Path(filename).parent.mkdir(parents=True, exist_ok=True)
        self.db = sqlite3.connect(filename, isolation_level=None, check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA busy_timeout=5000")
        self.db.executescript("""
        CREATE TABLE IF NOT EXISTS hosts (
          tenant TEXT NOT NULL, device_id TEXT NOT NULL, public_key TEXT NOT NULL,
          display_name TEXT NOT NULL, agreement_key TEXT NOT NULL, created_at REAL NOT NULL,
          PRIMARY KEY (tenant, device_id)
        );
        CREATE TABLE IF NOT EXISTS invites (
          invite_id TEXT PRIMARY KEY, tenant TEXT NOT NULL, host_id TEXT NOT NULL,
          pairing_version INTEGER NOT NULL, public_key TEXT NOT NULL, agreement_key TEXT NOT NULL,
          display_name TEXT NOT NULL, scopes TEXT NOT NULL, expires_at REAL NOT NULL,
          used INTEGER NOT NULL DEFAULT 0, created_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS pairings (
          pairing_id TEXT PRIMARY KEY, tenant TEXT NOT NULL, host_id TEXT NOT NULL,
          phone_id TEXT NOT NULL, host_key TEXT NOT NULL, phone_key TEXT NOT NULL,
          host_agreement TEXT NOT NULL, phone_agreement TEXT NOT NULL, scopes TEXT NOT NULL,
          pairing_version INTEGER NOT NULL, revocation_version INTEGER NOT NULL DEFAULT 0,
          created_at REAL NOT NULL, revoked_at REAL
        );
        CREATE TABLE IF NOT EXISTS seen_operations (
          pairing_id TEXT NOT NULL, operation_id TEXT NOT NULL, kind TEXT NOT NULL,
          created_at REAL NOT NULL, PRIMARY KEY (pairing_id, operation_id)
        );
        CREATE TABLE IF NOT EXISTS connection_generations (
          tenant TEXT NOT NULL, device_id TEXT NOT NULL, generation INTEGER NOT NULL,
          PRIMARY KEY (tenant, device_id)
        );
        """)

    def host(self, tenant: str, device: str):
        return self.db.execute("SELECT * FROM hosts WHERE tenant=? AND device_id=?", (tenant, device)).fetchone()

    def register_host(self, tenant: str, device: str, public_key: str, agreement: str, name: str):
        self.db.execute("""
            INSERT INTO hosts(tenant,device_id,public_key,agreement_key,display_name,created_at)
            VALUES(?,?,?,?,?,?) ON CONFLICT(tenant,device_id) DO UPDATE SET
            public_key=excluded.public_key, agreement_key=excluded.agreement_key, display_name=excluded.display_name
        """, (tenant, device, public_key, agreement, name, now()))

    def invite(self, invite_id: str):
        return self.db.execute("SELECT * FROM invites WHERE invite_id=?", (invite_id,)).fetchone()

    def create_invite(self, tenant: str, host: str, public_key: str, agreement: str, name: str, scopes: list[str], ttl: int = 300):
        invite_id = str(uuid.uuid4()).upper()
        self.db.execute("INSERT INTO invites VALUES(?,?,?,?,?,?,?,?,?,?,?)", (invite_id, tenant, host, 1, public_key, agreement, name, json.dumps(scopes), now() + min(max(ttl, 30), 300), 0, now()))
        return self.invite(invite_id)

    def pairing(self, pairing_id: str):
        return self.db.execute("SELECT * FROM pairings WHERE pairing_id=?", (pairing_id,)).fetchone()

    def binding(self, pairing_id: str, tenant: str):
        row = self.pairing(pairing_id)
        if not row or row["tenant"] != tenant or row["revoked_at"] is not None:
            return None
        return row

    def create_pairing(self, invite: sqlite3.Row, request: dict[str, Any], scopes: list[str], pairing_id: str | None = None):
        pairing_id = pairing_id or str(uuid.uuid4()).upper()
        self.db.execute("INSERT INTO pairings VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)", (pairing_id, invite["tenant"], invite["host_id"], request["phoneDeviceId"], invite["public_key"], request["phonePublicKey"], invite["agreement_key"], request["phoneAgreementPublicKey"], json.dumps(scopes), invite["pairing_version"], 0, now(), None))
        self.db.execute("UPDATE invites SET used=1 WHERE invite_id=?", (invite["invite_id"],))
        return self.pairing(pairing_id)

    def next_generation(self, tenant: str, device: str) -> int:
        row = self.db.execute(
            "SELECT generation FROM connection_generations WHERE tenant=? AND device_id=?", (tenant, device)
        ).fetchone()
        value = int(row["generation"]) + 1 if row else 1
        self.db.execute(
            "INSERT INTO connection_generations VALUES(?,?,?) ON CONFLICT(tenant,device_id) DO UPDATE SET generation=excluded.generation",
            (tenant, device, value),
        )
        return value

    def revoke(self, pairing_id: str):
        row = self.pairing(pairing_id)
        if not row or row["revoked_at"] is not None: return row
        version = int(row["revocation_version"]) + 1
        self.db.execute("UPDATE pairings SET revocation_version=?, revoked_at=? WHERE pairing_id=?", (version, now(), pairing_id))
        return self.pairing(pairing_id)


@dataclass
class Peer:
    ws: WebSocketServerProtocol
    tenant: str
    device: str
    public_key: str
    generation: int
    pairing: sqlite3.Row | None
    sequence: int = 0
    window_start: float = 0
    window_count: int = 0
    authenticated: bool = False
    received: int = 0

    @property
    def key(self):
        return (self.tenant, self.device, self.pairing["pairing_id"] if self.pairing else None)


class Relay:
    def __init__(self, store: Store, public_url: str, bootstrap: str):
        self.store, self.public_url, self.bootstrap = store, public_url, bootstrap
        # A phone can keep independent sockets open to multiple paired Macs.
        self.peers: dict[tuple[str, str, str | None], Peer] = {}
        self.pending_lookup: dict[str, tuple[WebSocketServerProtocol, str]] = {}
        self.pending_accept: dict[str, tuple[WebSocketServerProtocol, dict[str, Any], sqlite3.Row]] = {}
        self.lock = asyncio.Lock()

    def invitation(self, row: sqlite3.Row) -> dict[str, Any]:
        return {
            "inviteId": row["invite_id"], "tenantId": row["tenant"], "deviceId": row["host_id"],
            "pairingVersion": row["pairing_version"], "displayName": row["display_name"],
            "devicePublicKey": row["public_key"], "agreementPublicKey": row["agreement_key"],
            "scopes": json.loads(row["scopes"]), "expiresAt": iso(row["expires_at"]), "relay": self.public_url,
        }

    async def send(self, ws: WebSocketServerProtocol, frame: dict[str, Any]):
        await ws.send(canonical(frame))

    async def failure(self, ws: WebSocketServerProtocol, recipient: str, code: str, *, tenant: str = "unbound", pairing: sqlite3.Row | None = None, generation: int = 0):
        frame = make_frame("error", tenant, "relay", recipient, {"code": code, "retryable": code in {"offline", "stale"}, "serverTime": iso(), "currentGeneration": generation})
        if pairing:
            frame.update(pairingId=pairing["pairing_id"], pairingVersion=pairing["pairing_version"], revocationVersion=pairing["revocation_version"], scopeDigest=scope_digest(json.loads(pairing["scopes"])), connectionGeneration=generation)
        await self.send(ws, frame)

    async def register(self, ws: WebSocketServerProtocol, frame: dict[str, Any]):
        payload = frame["payload"]
        if frame["type"] == "pairing.invite.lookup":
            invite_id = payload.get("inviteId")
            row = self.store.invite(invite_id)
            if not row or row["used"] or row["expires_at"] <= now(): return await self.failure(ws, frame["sourceDeviceId"], "expired")
            host = self.peers.get((row["tenant"], row["host_id"], None))
            if not host: return await self.failure(ws, frame["sourceDeviceId"], "offline")
            if invite_id in self.pending_lookup: return await self.failure(ws, frame["sourceDeviceId"], "conflict")
            self.pending_lookup[invite_id] = (ws, frame["sourceDeviceId"])
            return await self.send(host.ws, frame)
        if frame["type"] == "pairing.invite.accept":
            invite_id = payload.get("inviteId")
            invite = self.store.invite(invite_id)
            if not invite or invite["used"] or invite["expires_at"] <= now(): return await self.failure(ws, frame["sourceDeviceId"], "expired")
            requested = payload.get("requestedScopes")
            if (frame["tenantId"] != invite["tenant"] or frame["targetDeviceId"] != invite["host_id"]
                    or frame.get("pairingVersion") != invite["pairing_version"]
                    or frame["sourceDeviceId"] != payload.get("phoneDeviceId")
                    or not isinstance(requested, list) or not all(isinstance(v, str) for v in requested)
                    or "session.read" not in requested or len(set(requested)) != len(requested)
                    or not set(requested).issubset(json.loads(invite["scopes"]))):
                return await self.failure(ws, frame["sourceDeviceId"], "rejected")
            if invite_id in self.pending_accept:
                return await self.failure(ws, frame["sourceDeviceId"], "conflict")
            try: verify(frame, payload["phonePublicKey"])
            except Exception: return await self.failure(ws, frame["sourceDeviceId"], "rejected")
            host = self.peers.get((invite["tenant"], invite["host_id"], None))
            if not host: return await self.failure(ws, frame["sourceDeviceId"], "offline")
            self.pending_accept[invite_id] = (ws, frame, invite)
            return await self.send(host.ws, frame)
        if frame["type"] == "pairing.revoke":
            row = self.store.binding(frame.get("pairingId", ""), frame["tenantId"])
            if not row: return await self.failure(ws, frame["sourceDeviceId"], "revoked")
            if row["phone_id"] != frame["sourceDeviceId"] or payload.get("pairingId") != row["pairing_id"]:
                raise ValueError("revoke route")
            try: verify(frame, row["phone_key"])
            except Exception: return await self.failure(ws, frame["sourceDeviceId"], "rejected")
            revoked = self.store.revoke(row["pairing_id"])
            if revoked: await self.broadcast_revoked(revoked)
            return

    async def handshake(self, ws: WebSocketServerProtocol, frame: dict[str, Any]) -> Peer | None:
        if frame["type"] != "device.hello": return None
        p = frame["payload"]
        tenant, device, public = frame["tenantId"], p.get("deviceId"), p.get("publicKey")
        if device != frame["sourceDeviceId"] or not valid_id(device): return None
        pairing = None
        if frame.get("pairingId"):
            pairing = self.store.pairing(frame["pairingId"])
            if not pairing or pairing["tenant"] != tenant or pairing["phone_id"] != device or pairing["phone_key"] != public:
                if os.environ.get("LONGRUN_RELAY_DEBUG"): print("handshake binding mismatch", flush=True)
                return None
            if pairing["revoked_at"] is not None:
                verify(frame, public)
                await self.failure(ws, device, "revoked", tenant=tenant, pairing=pairing)
                return None
            if int(p.get("lastRevocationVersion", -1)) != int(pairing["revocation_version"]):
                if os.environ.get("LONGRUN_RELAY_DEBUG"): print("handshake rev mismatch", flush=True)
                return None
        else:
            host = self.store.host(tenant, device)
            if not host or host["public_key"] != public: return None
            pairing = None
        try: verify(frame, public)
        except Exception: return None
        generation = self.store.next_generation(tenant, device)
        peer = Peer(ws, tenant, device, public, generation, pairing)
        peer._client_nonce = p.get("clientNonce")
        challenge = {"clientNonce": p.get("clientNonce"), "nonce": b64url(secrets.token_bytes(32)), "algorithm": "Ed25519"}
        peer._nonce = challenge["nonce"]
        extras = dict(pairing_id=pairing["pairing_id"], pairing_version=pairing["pairing_version"], revocation_version=pairing["revocation_version"], scope_digest=scope_digest(json.loads(pairing["scopes"]))) if pairing else {}
        await self.send(ws, make_frame("device.challenge", tenant, "relay", device, challenge, generation=generation, **extras))
        return peer

    async def finish_handshake(self, peer: Peer, frame: dict[str, Any]):
        if frame["type"] != "device.proof" or frame.get("connectionGeneration") != peer.generation: raise ValueError("stale")
        if (frame["payload"].get("nonce") != peer._nonce or frame["payload"].get("clientNonce") != peer._client_nonce
                or frame["tenantId"] != peer.tenant or frame["sourceDeviceId"] != peer.device
                or frame["targetDeviceId"] != "relay"):
            raise ValueError("rejected")
        verify(frame, peer.public_key)
        previous = self.peers.get(peer.key)
        if previous and previous.generation >= peer.generation: raise ValueError("stale")
        caps = ["snapshot.v1", "pairing-revoke.v1"]
        if peer.pairing:
            if not self.store.binding(peer.pairing["pairing_id"], peer.tenant): raise ValueError("revoked")
            scopes = set(json.loads(peer.pairing["scopes"]))
            if "account.manage" in scopes: caps.append("account.manage.v1")
            if "account.catalog" in scopes: caps.append("account.catalog.v1")
            if "pool.manage" in scopes: caps.append("pool.manage.v1")
            if "decision.submit" in scopes or "session.control" in scopes: caps.append("decision-receipt.v1")
        extras = dict(pairing_id=peer.pairing["pairing_id"], pairing_version=peer.pairing["pairing_version"], revocation_version=peer.pairing["revocation_version"], scope_digest=scope_digest(json.loads(peer.pairing["scopes"]))) if peer.pairing else {}
        peer.authenticated = True
        self.peers[peer.key] = peer
        await self.send(peer.ws, make_frame("device.accepted", peer.tenant, "relay", peer.device, {"nonce": peer._nonce, "capabilities": caps}, generation=peer.generation, **extras))
        if previous: await previous.ws.close(code=1000, reason="reconnected")

    async def route(self, peer: Peer, frame: dict[str, Any]):
        if frame["sourceDeviceId"] != peer.device or frame["tenantId"] != peer.tenant: raise ValueError("route")
        kind = frame["type"]
        if not peer.pairing and kind in {"pairing.check", "pairing.revoke"}:
            row = self.store.pairing(frame.get("pairingId", ""))
            if (not row or frame["targetDeviceId"] != "relay" or row["host_id"] != peer.device
                    or row["tenant"] != peer.tenant or row["host_key"] != peer.public_key
                    or frame.get("connectionGeneration") != peer.generation
                    or frame["payload"].get("pairingId") != row["pairing_id"]
                    or frame.get("scopeDigest") != scope_digest(json.loads(row["scopes"]))
                    or frame.get("pairingVersion") != row["pairing_version"]
                    or frame.get("revocationVersion") != 0):
                raise ValueError("host pairing route")
            verify(frame, peer.public_key)
            if kind == "pairing.revoke":
                row = self.store.revoke(row["pairing_id"])
            if row["revoked_at"] is not None:
                await self.broadcast_revoked(row)
            return
        if peer.pairing:
            if kind not in {"sync.request", "decision.submit", "pool.update", "catalog.update", "pairing.revoke"}:
                raise ValueError("phone direction")
            row = self.store.binding(peer.pairing["pairing_id"], peer.tenant)
            if (not row or frame.get("pairingId") != row["pairing_id"] or frame.get("revocationVersion") != row["revocation_version"]
                    or frame.get("pairingVersion") != row["pairing_version"] or frame.get("connectionGeneration") != peer.generation
                    or frame.get("scopeDigest") != scope_digest(json.loads(row["scopes"]))):
                raise ValueError("stale")
            if kind == "pairing.revoke":
                if frame["targetDeviceId"] != "relay": raise ValueError("revoke target")
                return await self.register(peer.ws, frame)
            if frame["targetDeviceId"] != row["host_id"]: raise ValueError("target")
            target = (peer.tenant, row["host_id"], None)
        else:
            if kind not in {"session.snapshot", "session.event", "decision.receipt", "catalog.receipt", "host.status"}:
                raise ValueError("host direction")
            row = self.store.binding(frame.get("pairingId", ""), peer.tenant)
            if not row:
                return await self.failure(peer.ws, peer.device, "revoked", tenant=peer.tenant)
            if (row["host_id"] != peer.device or row["phone_id"] != frame["targetDeviceId"]
                    or row["host_key"] != peer.public_key or frame.get("pairingVersion") != row["pairing_version"]
                    or frame.get("revocationVersion") != row["revocation_version"]
                    or frame.get("scopeDigest") != scope_digest(json.loads(row["scopes"]))):
                raise ValueError("route")
            target = (peer.tenant, row["phone_id"], row["pairing_id"])
        scopes = set(json.loads(row["scopes"]))
        if "account.manage" in scopes and kind not in {"pairing.revoke"}:
            payload = frame["payload"]
            if not isinstance(payload.get("sealed"), str) or not payload["sealed"] or set(payload) - {"sealed", "operationId"}:
                raise ValueError("sealed frame required")
        if kind == "catalog.update" and "account.manage" not in scopes: raise ValueError("scope")
        verify(frame, peer.public_key)
        if peer.pairing:
            if type(frame.get("sequence")) is not int or frame["sequence"] <= peer.received: raise ValueError("sequence")
            peer.received = frame["sequence"]
        recipient = self.peers.get(target)
        if not recipient or (not peer.pairing and frame.get("connectionGeneration") != recipient.generation):
            return await self.failure(peer.ws, peer.device, "offline", tenant=peer.tenant, pairing=row, generation=frame.get("connectionGeneration", 0))
        if frame["type"] == "pool.update" and peer.pairing and "pool.manage" not in json.loads(peer.pairing["scopes"]): raise ValueError("scope")
        if frame["type"] == "decision.submit" and peer.pairing and not ({"decision.submit", "session.control"} & set(json.loads(peer.pairing["scopes"]))): raise ValueError("scope")
        if peer.pairing and kind in {"decision.submit", "pool.update", "catalog.update"}:
            op = frame["payload"].get("operationId")
            if not valid_id(op): raise ValueError("operation")
            try: self.store.db.execute("INSERT INTO seen_operations VALUES(?,?,?,?)", (peer.pairing["pairing_id"], op, frame["type"], now()))
            except sqlite3.IntegrityError: return
        await self.send(recipient.ws, frame)

    async def complete_pairing(self, frame: dict[str, Any]):
        invite_id = frame["payload"].get("grant", {}).get("inviteId")
        pending = self.pending_accept.get(invite_id)
        if not pending: return
        phone_ws, request, invite = pending
        current = self.store.invite(invite_id)
        if not current or current["used"] or current["expires_at"] <= now():
            self.pending_accept.pop(invite_id, None)
            return await self.failure(phone_ws, request["sourceDeviceId"], "expired")
        if frame["sourceDeviceId"] != invite["host_id"] or frame["targetDeviceId"] != request["sourceDeviceId"]:
            raise ValueError("grant route")
        verify(frame, invite["public_key"])
        grant = frame["payload"].get("grant", {})
        scopes = grant.get("grantedScopes", [])
        if (grant.get("pairingVersion") != invite["pairing_version"] or grant.get("revocationVersion") != 0
                or "session.read" not in scopes or not set(scopes).issubset(request["payload"]["requestedScopes"])):
            raise ValueError("grant scopes")
        expected_hash = b64url(hashlib.sha256(canonical(grant)).digest())
        if frame["payload"].get("bindingHash") != expected_hash or grant.get("inviteId") != invite_id or grant.get("tenantId") != invite["tenant"] or grant.get("deviceId") != invite["host_id"] or grant.get("devicePublicKey") != invite["public_key"] or grant.get("agreementPublicKey") != invite["agreement_key"] or grant.get("phoneDeviceId") != request["payload"].get("phoneDeviceId") or grant.get("phonePublicKey") != request["payload"].get("phonePublicKey") or grant.get("phoneAgreementPublicKey") != request["payload"].get("phoneAgreementPublicKey") or grant.get("nonce") != request["payload"].get("nonce") or not valid_id(grant.get("pairingId")) or not set(scopes).issubset(set(json.loads(invite["scopes"]))): raise ValueError("grant")
        row = self.store.create_pairing(invite, request["payload"], scopes, grant.get("pairingId"))
        await self.send(phone_ws, frame)
        self.pending_accept.pop(invite_id, None)
        return row

    async def broadcast_revoked(self, row: sqlite3.Row):
        scope = scope_digest(json.loads(row["scopes"]))
        for key in [(row["tenant"], row["host_id"], None), (row["tenant"], row["phone_id"], row["pairing_id"])]:
            peer = self.peers.get(key)
            if peer:
                frame = make_frame("pairing.revoked", row["tenant"], "relay", peer.device, {"pairingId": row["pairing_id"], "revocationVersion": row["revocation_version"], "effectiveAt": iso(), "reason": "revoked"}, pairing_id=row["pairing_id"], pairing_version=row["pairing_version"], revocation_version=row["revocation_version"], scope_digest=scope, generation=peer.generation, sequence=peer.sequence + 1)
                peer.sequence += 1
                try: await self.send(peer.ws, frame)
                except ConnectionClosed: pass

    async def handler(self, ws: WebSocketServerProtocol, path: str | None = None):
        websocket_path = path.split("?", 1)[0].rstrip("/") if path else "/v1/ws"
        if websocket_path not in {"/v1/ws", "/LongRun/v1/ws"}:
            await ws.close(code=1008, reason="path")
            return
        peer: Peer | None = None
        try:
            async for raw in ws:
                data = raw.encode() if isinstance(raw, str) else raw
                frame = parse_frame(data)
                if os.environ.get("LONGRUN_RELAY_DEBUG"):
                    print("relay frame", "bound" if peer else "unbound", flush=True)
                if peer:
                    stamp = now()
                    if stamp - peer.window_start >= 60: peer.window_start, peer.window_count = stamp, 0
                    peer.window_count += 1
                    if peer.window_count > 120: raise ValueError("rate limit")
                if peer is None:
                    if frame["type"] == "device.hello":
                        peer = await self.handshake(ws, frame)
                        if not peer: raise ValueError("rejected")
                    elif frame["type"] == "pairing.invite.lookup":
                        await self.register(ws, frame)
                    elif frame["type"] == "pairing.invite.accept":
                        await self.register(ws, frame)
                    else: raise ValueError("handshake")
                    continue
                if not peer.authenticated:
                    await self.finish_handshake(peer, frame)
                    continue
                if self.peers.get(peer.key) is not peer: raise ValueError("stale")
                if frame["sourceDeviceId"] != peer.device or frame["tenantId"] != peer.tenant:
                    raise ValueError("route")
                if frame["type"] == "pairing.invite.created":
                    invite_id = frame["payload"].get("inviteId")
                    pending = self.pending_lookup.get(invite_id)
                    if not pending: continue
                    invite = self.store.invite(invite_id)
                    if (peer.pairing or not invite or invite["host_id"] != peer.device or invite["tenant"] != peer.tenant
                            or pending[1] != frame["targetDeviceId"]):
                        raise ValueError("invite route")
                    verify(frame, peer.public_key)
                    self.pending_lookup.pop(invite_id, None)
                    try: await self.send(pending[0], frame)
                    except ConnectionClosed: pass
                    continue
                if frame["type"] == "pairing.invite.reject" and not peer.pairing:
                    invite_id = frame["payload"].get("inviteId")
                    pending = self.pending_accept.get(invite_id)
                    if not pending: continue
                    phone, request, invite = pending
                    if (invite["tenant"] != peer.tenant or invite["host_id"] != peer.device
                            or frame["targetDeviceId"] != request["sourceDeviceId"]
                            or frame["payload"].get("nonce") != request["payload"]["nonce"]):
                        raise ValueError("reject route")
                    verify(frame, peer.public_key)
                    self.pending_accept.pop(invite_id, None)
                    self.store.db.execute("UPDATE invites SET used=1 WHERE invite_id=?", (invite_id,))
                    try: await self.failure(phone, request["sourceDeviceId"], "rejected")
                    except ConnectionClosed: pass
                    continue
                if frame["type"] == "pairing.bound":
                    if peer.pairing: raise ValueError("pairing owner")
                    await self.complete_pairing(frame)
                else:
                    await self.route(peer, frame)
        except (ConnectionClosed, asyncio.CancelledError):
            pass
        except Exception as error:
            if os.environ.get("LONGRUN_RELAY_DEBUG"):
                print("relay reject", type(error).__name__, flush=True)
            try: await ws.close(code=1008, reason="rejected")
            except Exception: pass
        finally:
            if peer and self.peers.get(peer.key) is peer:
                self.peers.pop(peer.key, None)
                row = peer.pairing
                if row is not None and self.store.binding(row["pairing_id"], peer.tenant):
                    host = self.peers.get((peer.tenant, row["host_id"], None))
                    if host:
                        offline = make_frame("device.offline", peer.tenant, "relay", host.device, {},
                                             pairing_id=row["pairing_id"], pairing_version=row["pairing_version"],
                                             revocation_version=row["revocation_version"],
                                             scope_digest=scope_digest(json.loads(row["scopes"])), generation=peer.generation)
                        try: await self.send(host.ws, offline)
                        except ConnectionClosed: pass
            for pending in (self.pending_lookup, self.pending_accept):
                for invite_id, entry in list(pending.items()):
                    if entry[0] is ws: pending.pop(invite_id, None)

    async def start(self, host: str, port: int, health_port: int, tls: ssl.SSLContext | None):
        ws_server = await serve(self.handler, host, port, ssl=tls, max_size=MAX_FRAME, compression=None, ping_interval=20)
        from skins import Skins
        import distribution
        skins = Skins.configured()
        async def health(reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
            try:
                header = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 2)
                lines = header.decode(errors="ignore").split("\r\n")
                first = lines[0].split(" ")
                method, path = first[0], first[1] if len(first) > 1 else "/"
                path, _, query = path.partition("?")
                fields = {line.split(":", 1)[0].lower(): line.split(":", 1)[1].strip() for line in lines[1:] if ":" in line}
                if (skins and skins.downloads and method in ("GET", "HEAD")
                        and (match := distribution.ARCHIVE.fullmatch(path))):
                    await distribution.download(skins.downloads, skins.root / "metrics.sqlite3", method, match, fields, writer)
                    return
                if path in {"/LongRun", "/LongRun/"}:
                    path = "/"
                elif path.startswith("/LongRun/"):
                    path = path[len("/LongRun"):]
                path = path.rstrip("/") or "/"
                length = int(fields.get("content-length", "0") or "0")
                if skins and path.startswith("/v1/skins/"):
                    await skins.handle(method, path[len("/v1/skins"):], fields, length, reader, writer, query)
                    return
                if not 0 <= length <= MAX_FRAME: raise ValueError("invalid length")
                body_bytes = await asyncio.wait_for(reader.readexactly(length), 5) if length else b""
                status, result = 404, {"ok": False}
                content_type = "application/json"
                if method == "GET" and path in {"/", "/healthz", "/readyz"}:
                    status, result = 200, {"ok": True, "service": "longrun-relay", "protocol": 1, "connections": len(self.peers)}
                    if path == "/":
                        content_type = "text/html; charset=utf-8"
                        endpoint = html.escape(self.public_url, quote=True)
                        body = (
                            "<!doctype html><html lang=\"zh-CN\"><meta charset=\"utf-8\">"
                            "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
                            "<title>LongRun Relay</title><style>body{font:16px system-ui;max-width:40rem;"
                            "margin:4rem auto;padding:0 1.25rem;color:#20202a}code{word-break:break-all}"
                            ".ok{color:#16834b}</style><h1>LongRun Relay</h1>"
                            "<p class=\"ok\">服务已启动，等待 Mac 与手机连接。</p>"
                            f"<p>WebSocket <code>{endpoint}</code></p>"
                            "<p>Relay 只转发已认证的实时帧，不保存完整会话正文。</p></html>"
                        ).encode()
                        writer.write(
                            f"HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\n"
                            f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode() + body
                        )
                        await writer.drain()
                        return
                elif method == "POST" and path in {"/v1/hosts/register", "/v1/invites"}:
                    if not secrets.compare_digest(fields.get("authorization", ""), "Bearer " + self.bootstrap):
                        status, result = 401, {"ok": False, "error": "unauthorized"}
                    else:
                        payload = json.loads(body_bytes.decode())
                        if path.endswith("/register"):
                            required = [payload.get(k) for k in ("tenantId", "deviceId", "publicKey", "agreementPublicKey", "displayName")]
                            if not all(isinstance(value, str) and value for value in required): raise ValueError("invalid host")
                            unb64(payload["publicKey"]); unb64(payload["agreementPublicKey"])
                            self.store.register_host(payload["tenantId"], payload["deviceId"], payload["publicKey"], payload["agreementPublicKey"], payload["displayName"])
                            status, result = 201, {"ok": True}
                        else:
                            host = self.store.host(payload.get("tenantId", ""), payload.get("deviceId", ""))
                            if not host or host["public_key"] != payload.get("publicKey"):
                                status, result = 403, {"ok": False, "error": "host_not_registered"}
                            else:
                                row = self.store.create_invite(host["tenant"], host["device_id"], host["public_key"], host["agreement_key"], host["display_name"], payload.get("scopes", ["session.read", "account.catalog", "pool.read"]))
                                status, result = 201, self.invitation(row)
                body = json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode()
                reason = {200: "OK", 201: "Created", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found"}.get(status, "Bad Request")
                writer.write(f"HTTP/1.1 {status} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode() + body)
                await writer.drain()
            except (ConnectionError, asyncio.IncompleteReadError):
                # Clients can cancel downloads and in-flight usage reports.
                return
            except Exception:
                body = json.dumps({"ok": False, "error": "bad_request"}).encode()
                writer.write(f"HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode() + body)
                await writer.drain()
            finally: writer.close()
        health_server = await asyncio.start_server(health, host, health_port)
        return ws_server, health_server


def scope_digest(scopes: list[str]) -> str:
    return b64url(hashlib.sha256(("\n".join(sorted(scopes))).encode()).digest())


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--health-port", type=int, default=8766)
    parser.add_argument("--db", default=os.environ.get("LONGRUN_RELAY_DB", "relay.sqlite3"))
    parser.add_argument("--cert")
    parser.add_argument("--key")
    args = parser.parse_args()
    token = os.environ.get("LONGRUN_RELAY_BOOTSTRAP_TOKEN")
    if not token: raise SystemExit("LONGRUN_RELAY_BOOTSTRAP_TOKEN is required")
    context = None
    if bool(args.cert) != bool(args.key): raise SystemExit("--cert and --key must be provided together")
    if args.cert:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(args.cert, args.key)
    local_host = args.host in {"127.0.0.1", "localhost", "::1"}
    if not context and not local_host and os.environ.get("LONGRUN_RELAY_ALLOW_INSECURE") != "1":
        raise SystemExit("TLS certificate is required for non-loopback Relay listeners")
    relay = Relay(Store(args.db), os.environ.get("LONGRUN_RELAY_PUBLIC_URL", f"ws://{args.host}:{args.port}/v1/ws"), token)
    async def run():
        servers = await relay.start(args.host, args.port, args.health_port, context)
        try: await asyncio.Future()
        finally:
            for server in servers: server.close(); await server.wait_closed()
    asyncio.run(run())


if __name__ == "__main__": main()
