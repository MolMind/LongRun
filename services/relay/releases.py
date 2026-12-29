"""Private staging queue and publisher for signed LongRun releases."""
import asyncio
import base64
import fcntl
import hashlib
import json
import os
import re
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

PUBLIC_KEY = "qp7iol9rkGCdNCVeYZUf7X1B3nX/Le43Jukn6dvfMPo="
MAX_SIZE = 250_000_000


class Conflict(ValueError):
    pass


def check(condition, message="参数错误"):
    if not condition:
        raise ValueError(message)


def atomic(path, data, public=False):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        temp = Path(f.name)
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    try:
        if public:
            temp.chmod(0o644)
        temp.replace(path)
    finally:
        temp.unlink(missing_ok=True)


def verify(envelope, key=PUBLIC_KEY):
    raw = base64.b64decode(envelope["payload"], validate=True)
    signature = base64.b64decode(envelope["signature"], validate=True)
    Ed25519PublicKey.from_public_bytes(base64.b64decode(key)).verify(signature, raw)
    return json.loads(raw)


def digest(path):
    with path.open("rb") as f:
        value = hashlib.sha256()
        while chunk := f.read(1048576):
            value.update(chunk)
        return value.hexdigest()


def filename(item):
    return f"LongRun-{item['version']}.dmg"


def version(value):
    check(isinstance(value, str) and re.fullmatch(r"[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,5}", value), "版本号格式应为 x.y.z")
    return tuple(map(int, value.split(".")))


class Releases:
    def __init__(self, root):
        self.root = Path(root)
        self.root.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.state = self.root / "state.json"
        self.uploading = False

    @contextmanager
    def locked(self):
        with (self.root / "lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield json.loads(self.state.read_bytes())

    def save(self, state):
        atomic(self.state, json.dumps(state, ensure_ascii=False).encode())

    def status(self):
        with self.locked() as state:
            return state

    def stage(self, path, size, checksum, actor):
        with self.locked() as state:
            if state.get("pending"):
                raise Conflict("已有待发布任务，请等待完成或取消")
            target = self.root / "draft.dmg"
            path.replace(target)
            state["draft"] = dict(bytes=size, sha256=checksum, actor=actor)
            self.save(state)
            return state

    def change(self, data, actor):
        with self.locked() as state:
            current = state["current"]
            pending = state.get("pending")
            if data["base"] != current["revision"]:
                raise Conflict("线上版本已变更，请刷新")
            if data["action"] == "cancel":
                if not pending or pending["revision"] != data["revision"]:
                    raise Conflict("发布任务已变更")
                state.pop("pending")
                state.pop("error", None)
                self.save(state)
                return state
            if pending:
                raise Conflict("已有待发布任务")
            action = data["action"]
            if action == "release":
                draft = state.get("draft")
                check(draft and draft["sha256"] == data["sha256"], "草稿已变更，请重新上传")
                check(type(data["build"]) is int and current["build"] < data["build"] <= 2147483647,
                      "构建号必须高于线上版本")
                check(version(data["version"]) > version(current["version"]), "版本号必须高于线上版本")
                item = dict(draft, version=data["version"], build=data["build"])
            else:
                check(action == "policy")
                item = current.copy()
            floor = data["minimumBuild"]
            force = data["force"]
            check(type(force) is bool and type(floor) is int and 1 <= floor <= item["build"],
                  "最低支持构建号超出范围")
            if action == "policy" and floor == current["floor"] and force == current["force"]:
                return state
            check(force or floor < item["build"], "普通更新的最低支持构建号必须低于目标构建号")
            state["pending"] = dict(item, floor=floor, force=force,
                minimumBuild=item["build"] if force else floor, actor=actor,
                revision=max(current["revision"] + 1, time.time_ns() // 1_000_000))
            state.pop("error", None)
            self.save(state)
            return state

    async def handle(self, method, path, length, reader, actor):
        if method == "GET" and path == "/releases":
            return await asyncio.to_thread(self.status)
        if method == "POST" and path == "/releases":
            check(0 < length <= 4096)
            data = json.loads(await asyncio.wait_for(reader.readexactly(length), 5))
            check(isinstance(data, dict))
            return await asyncio.to_thread(self.change, data, actor)
        check(method == "POST" and path == "/releases/upload" and 512 <= length <= MAX_SIZE, "请上传 250 MB 以内的 DMG")
        if self.uploading:
            raise Conflict("正在上传另一个安装包")
        self.uploading = True
        try:
            with tempfile.NamedTemporaryFile(dir=self.root, delete=False) as f:
                path = Path(f.name)
                checksum = hashlib.sha256()
                remaining = length
                deadline = asyncio.get_running_loop().time() + 300
                while remaining:
                    timeout = deadline - asyncio.get_running_loop().time()
                    block = await asyncio.wait_for(reader.readexactly(min(remaining, 512 * 1024)), timeout)
                    remaining -= len(block)
                    checksum.update(block)
                    await asyncio.to_thread(f.write, block)
                f.seek(-512, 2)
                check(f.read(4) == b"koly", "无效的 DMG 文件")
            return await asyncio.to_thread(self.stage, path, length, checksum.hexdigest(), actor)
        finally:
            self.uploading = False
            if 'path' in locals():
                path.unlink(missing_ok=True)


def sync_site(site, release, source):
    name = filename(release)
    target = site / name
    if target.exists():
        check(digest(target) == release["sha256"], "官网存在同名不同内容的安装包")
    else:
        atomic(target, source.read_bytes(), True)
    pages = {}
    for page in ("index.html", "zh.html"):
        text = (site / page).read_text()
        text, count = re.subn(r"LongRun-\d+\.\d+\.\d+\.dmg", name, text)
        check(count >= 2 and re.search(r"LongRun \d+\.\d+\.\d+", text), "官网缺少下载链接或版本")
        pages[page] = re.sub(r"LongRun \d+\.\d+\.\d+", "LongRun " + release["version"], text)
    sums = (site / "SHA256SUMS").read_text().splitlines()
    sums = [line for line in sums if not line.endswith("  " + name)]
    sums.append(release["sha256"] + "  " + name)
    pages["SHA256SUMS"] = "\n".join(sums) + "\n"
    for page, value in pages.items():
        atomic(site / page, value.encode(), True)


def publish(queue, updates, site, envelope, key=PUBLIC_KEY):
    signed = verify(envelope, key)
    with queue.locked() as state:
        job = state["pending"]
        check(signed == {k: job[k] for k in signed} and set(signed) == {
            "version", "build", "bytes", "sha256", "revision", "minimumBuild"})
        current = state["current"]
        live = verify(json.loads((updates / "latest.json").read_bytes()), key)
        check(live == signed or live == {k: current[k] for k in live}, "线上清单已变化")
        archive = updates / filename(job)
        if not archive.exists():
            draft = queue.root / "draft.dmg"
            check(digest(draft) == signed["sha256"])
            atomic(archive, draft.read_bytes(), True)
        check(archive.stat().st_size == signed["bytes"] and digest(archive) == signed["sha256"])
        if current["build"] != job["build"]:
            sync_site(site, signed, archive)
        atomic(updates / "latest.json", (json.dumps(envelope, separators=(",", ":")) + "\n").encode(), True)
        state["current"] = state.pop("pending")
        state["history"] = [job] + state["history"][:99]
        state.pop("error", None)
        if current["build"] != job["build"]:
            state.pop("draft", None)
        queue.save(state)
        if "draft" not in state:
            (queue.root / "draft.dmg").unlink(missing_ok=True)


def main():
    # Only the publishing host can write to the site and the update directory.
    queue = Releases("data/releases")
    action = sys.argv[1]
    if action in ("init", "publish"):
        updates = Path(os.environ.get("LONGRUN_UPDATES_DIR", ""))
        site = Path(os.environ.get("LONGRUN_SITE_DIR", ""))
        check(updates.is_absolute() and site.is_absolute(), "请配置更新目录和官网目录的绝对路径")
    if action == "init":
        check(not queue.state.exists())
        item = verify(json.loads((updates / "latest.json").read_bytes()))
        check(digest(updates / filename(item)) == item["sha256"])
        current = dict(item, force=False, floor=item["minimumBuild"], actor="migration")
        queue.save(dict(current=current, history=[current]))
    elif action == "pending":
        state = queue.status()
        print(json.dumps(dict(current=state["current"], pending=state.get("pending"))))
    elif action == "publish":
        publish(queue, updates, site, json.load(sys.stdin))
    elif action == "error":
        with queue.locked() as state:
            if state.get("pending", {}).get("revision") == int(sys.argv[2]):
                state["error"] = "签名机未找到匹配的本地验证包，或发布校验失败。请检查构建后重试。"
                queue.save(state)
    else:
        raise SystemExit(2)


if __name__ == "__main__":
    main()
