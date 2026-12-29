"""Start an isolated loopback Relay and run LongRun in demo mode."""

import argparse
import asyncio
import base64
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "services/relay"))
from server import Relay, Store


def b64(data):
    return base64.b64encode(data).decode()


async def demo(directory, check):
    key = Ed25519PrivateKey.generate()
    token = secrets.token_urlsafe(24)
    env = {k: v for k, v in os.environ.items() if not k.startswith("LONGRUN_")}
    os.environ.update(
        LONGRUN_SKIN_KEY=b64(key.private_bytes_raw()),
        LONGRUN_SKIN_ADMIN=token,
        LONGRUN_SKIN_DIR=str(directory / "market"),
    )
    relay = Relay(
        Store(str(directory / "relay.db")),
        "ws://127.0.0.1/v1/ws",
        secrets.token_urlsafe(32),
    )
    ws, http = await relay.start("127.0.0.1", 0, 0, None)
    base = "http://127.0.0.1:%d/LongRun/v1/skins" % http.sockets[0].getsockname()[1]
    env.update(
        LONGRUN_SKIN_URL=base,
        LONGRUN_DEMO_SKIN_DIR=str(directory),
        LONGRUN_DEMO_SKIN_PUBLIC_KEY=b64(key.public_key().public_bytes_raw()),
    )
    try:
        if check:
            env["LONGRUN_TEST_SKIN_ADMIN"] = token
            env["CFFIXED_USER_HOME"] = str(directory)
            env["HOME"] = str(directory)
            binary = str(directory / "CheckSkins")
            subprocess.run(
                [
                    "swiftc",
                    "-swift-version",
                    "6",
                    "Sources/LongRun/SkinLibrary.swift",
                    "Sources/LongRun/InstallationMetrics.swift",
                    "Sources/LongRun/SkinTheme.swift",
                    "Scripts/CheckSkins.swift",
                    "-o",
                    binary,
                ],
                cwd=ROOT,
                check=True,
            )
            cmd = [binary]
        else:
            print("管理后台", base + "/admin", flush=True)
            credential = directory / "demo-admin.token"
            with os.fdopen(os.open(credential, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w") as stream:
                stream.write(token)
            print("临时管理令牌文件（退出时删除）", credential, flush=True)
            cmd = ["swift", "run", "LongRun", "--demo"]
        process = await asyncio.create_subprocess_exec(*cmd, env=env, cwd=ROOT)
        return await process.wait()
    finally:
        for service in (ws, http):
            service.close()
            await service.wait_closed()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    with tempfile.TemporaryDirectory() as tmp:
        try:
            sys.exit(asyncio.run(demo(Path(tmp), parser.parse_args().check)))
        except KeyboardInterrupt:
            pass
