"""Sign the update policy for a verified LongRun DMG."""

import argparse
import base64
import hashlib
import json
from pathlib import Path
import plistlib
import time

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey


def encoded(data):
    return base64.b64encode(data).decode("ascii")


def main():
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--minimum-build", required=True, type=int)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument(
        "--key", type=Path,
        default=Path.home() / ".config" / "longrun-release" / "updates-ed25519",
    )
    args = parser.parse_args()
    info = plistlib.loads((root / "Resources/Info.plist").read_bytes())
    version = info["CFBundleShortVersionString"]
    build = int(info["CFBundleVersion"])
    if not 1 <= args.minimum_build <= build:
        parser.error("--minimum-build must be between 1 and the bundle build")
    if args.key.stat().st_mode & 0o077:
        parser.error("the signing key must be readable only by its owner")
    key = Ed25519PrivateKey.from_private_bytes(args.key.read_bytes())
    if encoded(key.public_key().public_bytes_raw()) != info["LongRunUpdatePublicKey"]:
        parser.error("the signing key does not match the app")
    dmg = root / "dist" / f"LongRun-{version}.dmg"
    with dmg.open("rb") as file:
        checksum = hashlib.sha256()
        while block := file.read(1_048_576):
            checksum.update(block)
        digest = checksum.hexdigest()
        size = file.tell()
    if not 1 <= size <= 250_000_000:
        parser.error("the DMG size is out of range")
    payload = json.dumps({
        "revision": time.time_ns() // 1_000_000,
        "version": version,
        "build": build,
        "minimumBuild": args.minimum_build,
        "bytes": size,
        "sha256": digest,
    }, separators=(",", ":")).encode()
    args.output.write_text(json.dumps({
        "payload": encoded(payload),
        "signature": encoded(key.sign(payload)),
    }, separators=(",", ":")) + "\n")


if __name__ == "__main__":
    main()
