#!/usr/bin/env python3
"""Read LongRun-owned Codex history without starting, resuming, or deleting a turn."""
from __future__ import annotations

import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import signal
import sqlite3
import subprocess
import tempfile
import time
import uuid

CLI = Path("/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
READ_METHODS = {
    "initialize",
    "account/read",
    "thread/list",
    "thread/read",
    "thread/turns/list",
}


def fail(message: str) -> None:
    raise SystemExit(f"verify-session-history: {message}")


def read_only_database(path: Path):
    if not path.is_file() or path.resolve() != path or path.stat().st_uid != os.getuid():
        fail(f"database is not a private regular file: {path}")
    return sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=2)


def check_root(value: str) -> Path:
    root = Path(value).expanduser().resolve(strict=True)
    if not re.fullmatch(r"longrun-codex-login\.[A-Za-z0-9]+", root.name):
        fail("login root must be a dedicated longrun-codex-login.* directory")
    if root.parent.resolve() != Path("/private/tmp").resolve():
        fail("login root must be under /private/tmp")
    home = root / "home"
    if not home.is_dir() or home.resolve() != home or home.stat().st_uid != os.getuid():
        fail("home directory is missing or not owned by the current user")
    if root.stat().st_mode & 0o022 or home.stat().st_mode & 0o022:
        fail("login directory permissions are too broad")
    return root


def owned_rows(home: Path, suffix: str | None):
    with read_only_database(home / "state_5.sqlite") as db:
        query = """
            SELECT id, cwd, archived, model, model_provider, tokens_used, thread_source
            FROM threads
            WHERE originator = 'longrun'
              AND model_provider = 'openai'
              AND thread_source = 'fixture'
              AND cwd LIKE '%/LongRunSessions-%/Profiles/%/LongRun-Validation'
              AND archived = 0
        """
        args: tuple[str, ...] = ()
        if suffix:
            query += " AND substr(id, -8) = ?"
            args = (suffix,)
        return db.execute(query + " ORDER BY created_at", args).fetchall()


@contextmanager
def rpc_reader(home: Path):
    temp = tempfile.TemporaryDirectory(prefix="longrun-history-read-")
    env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "LANG": "en_US.UTF-8",
        "HOME": temp.name,
        "CFFIXED_USER_HOME": temp.name,
        "TMPDIR": temp.name + "/",
        "CODEX_HOME": str(home),
        "NO_PROXY": "localhost,127.0.0.1,::1",
    }
    process = subprocess.Popen(
        [
            str(CLI),
            "app-server",
            "--listen",
            "stdio://",
            "--forced-login-method",
            "chatgpt",
            "--log-dir",
            temp.name,
            "-c",
            "analytics.enabled=false",
            "-c",
            "feedback.enabled=false",
            "-c",
            "check_for_update_on_startup=false",
        ],
        cwd=temp.name,
        env=env,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        bufsize=1,
    )
    serial = 0

    def call(method: str, **params):
        nonlocal serial
        if method not in READ_METHODS:
            fail(f"blocked non-read method: {method}")
        serial += 1
        assert process.stdin is not None
        process.stdin.write(json.dumps({"id": serial, "method": method, "params": params}) + "\n")
        process.stdin.flush()
        deadline = time.monotonic() + 20
        assert process.stdout is not None
        while time.monotonic() < deadline:
            line = process.stdout.readline()
            if not line:
                break
            message = json.loads(line)
            if message.get("id") == serial:
                if "error" in message:
                    fail(f"{method} returned an error")
                return message.get("result", {})
        fail(f"timed out reading {method}")

    try:
        initialized = call(
            "initialize",
            clientInfo={"name": "longrun-history-read", "version": "dev"},
            capabilities={"experimentalApi": True},
        )
        if Path(initialized.get("codexHome", "")).resolve() != home:
            fail("App Server selected a different Codex home")
        assert process.stdin is not None
        process.stdin.write('{"method":"initialized"}\n')
        process.stdin.flush()
        account = call("account/read", refreshToken=False)
        if (account.get("account") or {}).get("type") != "chatgpt":
            fail("dedicated login is not available")
        yield call
    finally:
        try:
            process.stdin.close()  # type: ignore[union-attr]
        except Exception:
            pass
        try:
            process.wait(timeout=4)
        except subprocess.TimeoutExpired:
            process.terminate()
            process.wait(timeout=6)
        temp.cleanup()


def inspect(call, row):
    thread_id, cwd, archived, model, provider, tokens, source = row
    if str(uuid.UUID(thread_id)) != thread_id:
        fail("thread ID is not a UUID")
    header = call("thread/read", threadId=thread_id, includeTurns=False).get("thread", {})
    if header.get("id") != thread_id or header.get("ephemeral") is not False:
        fail(f"thread ownership failed for {thread_id[-8:]}")
    turns = call(
        "thread/turns/list",
        threadId=thread_id,
        limit=100,
        itemsView="full",
        deferImages=True,
        sortDirection="asc",
    ).get("data", [])
    summaries = 0
    async_questions = 0
    user_messages = 0
    final_turns = 0
    for turn in turns:
        items = turn.get("items", [])
        user_messages += sum(item.get("type") == "userMessage" for item in items)
        finals = [
            item
            for item in items
            if item.get("type") == "agentMessage" and item.get("phase") == "final_answer"
        ]
        async_questions += sum(
            bool(item.get("questions")) and item.get("delivery") == "async" for item in finals
        )
        valid = [
            item
            for item in finals
            if item.get("delivery") != "async" and not item.get("questions")
            and str(item.get("text", "")).strip()
        ]
        if turn.get("status") == "completed" and valid:
            summaries += len(valid)
            final_turns += 1
    print(
        f"{thread_id[-8:]} title={header.get('name') or 'untitled'} "
        f"turns={len(turns)} userMessages={user_messages} summaries={summaries} "
        f"asyncQuestions={async_questions} status={header.get('status', {}).get('type', 'unknown')} "
        f"tokensDB={tokens} model={model}"
    )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--login-root", required=True, help="dedicated login root under /private/tmp")
    parser.add_argument("--suffix", help="optional 8-character thread suffix")
    args = parser.parse_args()
    if args.suffix and not re.fullmatch(r"[A-Fa-f0-9]{8}", args.suffix):
        fail("suffix must contain eight hexadecimal characters")
    root = check_root(args.login_root)
    home = root / "home"
    rows = owned_rows(home, args.suffix)
    if not rows:
        fail("no LongRun-owned persistent validation thread found")
    print(f"read-only account history, threads={len(rows)}")
    with rpc_reader(home) as call:
        listed = call(
            "thread/list",
            currentAccountOnly=True,
            includedThreadIds=[row[0] for row in rows],
            sourceKinds=["appServer", "vscode", "cli"],
            archived=False,
            useStateDbOnly=True,
            limit=100,
        ).get("data", [])
        listed_ids = {item.get("id") for item in listed}
        for row in rows:
            if row[0] not in listed_ids:
                fail(f"thread is missing from the account-scoped index: {row[0][-8:]}")
            inspect(call, row)
    print("no turn, approval, queue, archive or delete request was sent")


if __name__ == "__main__":
    main()
