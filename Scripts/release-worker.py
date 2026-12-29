"""Sign one pending release on the build Mac. Only local build artifacts are trusted."""
import base64
import hashlib
import json
from pathlib import Path
import plistlib
import shlex
import subprocess
import tempfile

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from service_config import service_url

ROOT = Path(__file__).resolve().parents[1]
TARGET = ROOT / "private/ops/release-target.json"


def remote(action, body=b""):
    target = json.loads(TARGET.read_bytes())
    if not all(Path(target[k]).is_absolute() for k in ("relay", "updates", "site")):
        raise ValueError("Expected absolute paths on the release host")
    command = "cd " + shlex.quote(target["relay"]) + " && " + shlex.join([
        "env", "LONGRUN_UPDATES_DIR=" + target["updates"], "LONGRUN_SITE_DIR=" + target["site"],
        "python3", "releases.py", *action.split(),
    ])
    return subprocess.run(
        ["/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "--", target["host"], command],
        input=body, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True, timeout=90,
    ).stdout


def approve(job, current):
    info = plistlib.loads((ROOT / "Resources/Info.plist").read_bytes())
    key_path = Path.home() / ".config/longrun-release/updates-ed25519"
    if key_path.stat().st_mode & 0o077:
        raise ValueError("Insecure signing key permissions")
    key = Ed25519PrivateKey.from_private_bytes(key_path.read_bytes())
    if key.public_key().public_bytes_raw() != base64.b64decode(info["LongRunUpdatePublicKey"]):
        raise ValueError("Signing key does not match this client")
    fields = ("version", "build", "sha256", "bytes")
    if type(job["revision"]) != int or job["revision"] <= current["revision"]:
        raise ValueError("Stale revision")
    if not 1 <= job["floor"] <= job["build"] or job["minimumBuild"] != (job["build"] if job["force"] else job["floor"]):
        raise ValueError("Invalid minimum build")
    if job["build"] == current["build"]:
        # Policy changes must refer to a previously signed package, even if dist was cleaned.
        url = service_url() + "/updates/"
        envelope = json.loads(subprocess.check_output(["/usr/bin/curl", "-fsS", "--max-time", "20", url + "latest.json"]))
        raw = base64.b64decode(envelope["payload"])
        key.public_key().verify(base64.b64decode(envelope["signature"]), raw)
        trusted = json.loads(raw)
        if any(job[k] != trusted[k] for k in fields) or trusted["revision"] not in (current["revision"], job["revision"]):
            raise ValueError("Policy does not match the published package")
    else:
        if job["build"] <= current["build"] or str(job["build"]) != info["CFBundleVersion"] or job["version"] != info["CFBundleShortVersionString"]:
            raise ValueError("Build metadata does not match the local project")
        dmg = ROOT / "dist" / ("LongRun-" + info["CFBundleShortVersionString"] + ".dmg")
        if dmg.stat().st_size != job["bytes"] or hashlib.sha256(dmg.read_bytes()).hexdigest() != job["sha256"]:
            raise ValueError("No matching local DMG")
    payload = json.dumps({k: job[k] for k in (*fields, "revision", "minimumBuild")}, separators=(",", ":")).encode()
    signed = json.dumps(dict(payload=base64.b64encode(payload).decode(),
                             signature=base64.b64encode(key.sign(payload)).decode())).encode()
    if job["build"] != current["build"]:
        with tempfile.TemporaryDirectory() as folder:
            check = Path(folder) / "check"
            manifest = Path(folder) / "manifest.json"
            manifest.write_bytes(signed)
            subprocess.run(["/usr/bin/swiftc", "-swift-version", "6", "Sources/LongRun/ClientUpdate.swift",
                            "Scripts/CheckUpdate.swift", "-o", check], cwd=ROOT, check=True)
            subprocess.run([check, info["LongRunUpdatePublicKey"], manifest, dmg], check=True)
    return signed


def main():
    state = json.loads(remote("pending"))
    job = state["pending"]
    if job:
        revision = job["revision"]
        if type(revision) is not int:
            raise ValueError("Invalid revision")
        try:
            remote("publish", approve(job, state["current"]))
        except Exception:
            remote("error " + str(revision))
            raise


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        # Subprocess exceptions can contain the remote command and private paths.
        raise SystemExit("Release worker failed (" + type(error).__name__ + ")") from None
