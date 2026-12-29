"""Machine-readable, scoped LongRun operations. Writes require --apply."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import sys
import time
import urllib.error
import urllib.request

from service_config import service_url

ROOT = Path(__file__).resolve().parents[1]



class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def api(route, data=None):
    base = service_url() + "/v1/skins/"
    scope = "releases" if route.startswith("releases") else "skins"
    token = os.getenv("LONGRUN_AGENT_" + scope.upper())
    if not token:
        credential = Path.home() / ".config/longrun-release" / (scope + ".token")
        if credential.stat().st_mode & 0o077:
            raise ValueError("Agent credential permissions must be 0600")
        token = credential.read_text().strip()
    mime = "application/octet-stream"
    if isinstance(data, dict):
        data = json.dumps(data).encode()
        mime = "application/json"
    request = urllib.request.Request(base + route, data=data,
        headers={"Authorization": "Bearer " + token, "Content-Type": mime})
    try:
        with urllib.request.build_opener(NoRedirect()).open(request, timeout=180) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        # Gateways may include authorization headers or internal hosts in error pages.
        raise ValueError(f"{route} HTTP {error.code}") from None


def release(args):
    state = api("releases")
    if args.command == "status":
        return state
    current = state["current"]
    job = dict(base=current["revision"], action=args.command)
    if args.command == "cancel":
        job.update(revision=args.revision)
    else:
        floor = args.minimum_build
        if args.minimum_version:
            known = {entry["version"]: entry["build"] for entry in state["history"]}
            if args.minimum_version not in known:
                raise ValueError("Unknown minimum version. Supply the verified --minimum-build instead")
            floor = known[args.minimum_version]
        job.update(force=args.force, minimumBuild=floor)
        if args.command == "release":
            info = plistlib.loads((ROOT / "Resources/Info.plist").read_bytes())
            version = info["CFBundleShortVersionString"]
            package = ROOT / "dist" / f"LongRun-{version}.dmg"
            if int(info["CFBundleVersion"]) <= current["build"]:
                raise ValueError("Increment the build for a release, or use policy for the live version")
            if not 512 <= package.stat().st_size <= 250_000_000:
                raise ValueError("Invalid DMG size")
            blob = package.read_bytes()
            job.update(version=version, build=int(info["CFBundleVersion"]), sha256=hashlib.sha256(blob).hexdigest())
            if not 1 <= floor <= job["build"] or (not args.force and floor == job["build"]):
                raise ValueError("Invalid minimum build")
            if args.apply:
                draft = api("releases/upload", blob)["draft"]
                if draft["sha256"] != job["sha256"]:
                    raise ValueError("Uploaded DMG differs from local build")
    if not args.apply:
        return dict(dryRun=True, request=job, current=current)
    result = api("releases", job)
    pending = result.get("pending")
    if pending and args.command != "cancel":
        deadline = time.monotonic() + 150
        while time.monotonic() < deadline:
            if result["current"]["revision"] == pending["revision"]:
                return result["current"]
            if result.get("pending") != pending or result.get("error"):
                raise ValueError(result.get("error", "Job superseded or cancelled"))
            time.sleep(3)
            result = api("releases")
        raise ValueError("Queued, check status before retrying")
    return result["current"]


def skin(args):
    state = api("manage")
    if args.command == "skins":
        return dict(slots=state["slots"], records={k: dict(live=r["live"], count=len(r["versions"]))
                                                    for k, r in state["records"].items()})
    if args.command == "skin-draft":
        spec = json.loads(args.spec.read_bytes())
        ident = spec["id"]
    else:
        ident = args.id
    record = state["records"].get(ident, dict(live=0, versions=[]))
    count = len(record["versions"])
    job = dict(id=ident, live=record["live"], base=count)
    if args.command == "skin-draft":
        template = spec["template"]
        files = record["versions"][-1]["files"].copy() if count else {}
        for slot, name in spec["files"].items():
            if slot not in state["slots"][template]:
                raise ValueError("Unknown skin slot")
            path = (args.spec.resolve().parent / name).resolve()
            if not path.is_relative_to(args.spec.resolve().parent) or path.suffix.lower() not in (".png", ".mp4"):
                raise ValueError("Assets must be PNG or MP4 files inside the specification folder")
            data = path.read_bytes()
            desc = dict(sha256=hashlib.sha256(data).hexdigest(), size=len(data))
            if args.apply:
                uploaded = api("upload", data)
                if uploaded["sha256"] != desc["sha256"]:
                    raise ValueError("Asset checksum mismatch")
                desc = uploaded
            files[slot] = desc
        if set(files) != set(state["slots"][template]):
            raise ValueError("Missing required skin slots")
        job.update(action="draft", name=spec["name"], edition=spec["edition"], template=template, files=files)
    else:
        job.update(action="publish", version=args.version)
    if not args.apply:
        return dict(dryRun=True, request=job)
    return api("manage", job)["records"][ident]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for cmd in ("status", "skins", "release", "policy", "cancel", "skin-draft", "skin-publish"):
        sub = commands.add_parser(cmd)
        if cmd in ("status", "skins"):
            continue
        sub.add_argument("--apply", action="store_true")
        if cmd in ("release", "policy"):
            floor = sub.add_mutually_exclusive_group(required=True)
            floor.add_argument("--minimum-build", type=int)
            floor.add_argument("--minimum-version", help="Resolve a previously published version to its build")
            mode = sub.add_mutually_exclusive_group(required=True)
            mode.add_argument("--force", action="store_true")
            mode.add_argument("--optional", dest="force", action="store_false")
        if cmd == "cancel":
            sub.add_argument("revision", type=int)
        if cmd == "skin-draft":
            sub.add_argument("spec", type=Path)
        if cmd == "skin-publish":
            sub.add_argument("id")
            sub.add_argument("version", type=int, help="0 to unpublish")
    args = parser.parse_args()
    try:
        result = skin(args) if args.command.startswith("skin") else release(args)
        print(json.dumps(result, ensure_ascii=False))
    except (OSError, ValueError, KeyError, TypeError) as error:
        message = str(error) if isinstance(error, ValueError) else "Check service connectivity and local files"
        print(json.dumps({"error": message}, ensure_ascii=False), file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
