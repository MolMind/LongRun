"""Local two-client protocol experiment. Only synthetic threads, no desktop app."""

import asyncio as a
import json
import tempfile
import uuid
from pathlib import Path

import websockets

cli = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
j = json.dumps


class Client:
    async def open(self):
        self.events = []
        self.n = 0
        self.sock = await websockets.unix_connect(
            str(d / "s"), uri="ws://localhost", max_size=16000000
        )
        self.task = a.create_task(self.reader())
        r = await self.rpc(
            "initialize",
            clientInfo=dict(name="longrun", version="dev"),
            capabilities=dict(experimentalApi=True),
        )
        assert Path(r["codexHome"]).resolve() == d / "home"
        await self.sock.send(j(dict(method="initialized")))
        assert (await self.rpc("account/read", refreshToken=False))["account"] is None
        return self

    async def reader(self):
        async for msg in self.sock:
            e = json.loads(msg)
            if "method" in e:
                self.events.append(e)
            elif e["id"] == self.n:
                self.fut.set_result(e)

    async def rpc(self, m, **kw):
        self.n += 1
        self.fut = a.get_running_loop().create_future()
        await self.sock.send(j(dict(method=m, id=self.n, params=kw)))
        r = await a.wait_for(self.fut, 8)
        if "error" in r:
            raise ValueError(r["error"])
        return r["result"]

    def req(self):
        return [e for e in self.events if "id" in e]

    def ev(self, m):
        return [e["params"] for e in self.events if e["method"] == m]

    async def reply(self, q, x):
        await self.sock.send(j(dict(id=q["id"], result=x)))


async def provider(r, w):
    h = await r.readuntil(b"\r\n\r\n")
    if not h.startswith(b"POST /v1/responses "):
        w.write(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
        await w.drain()
        w.close()
        return
    n = int(h.lower().split(b"content-length: ")[1].splitlines()[0])
    data = json.loads(await r.readexactly(n))
    posts.append(data)
    i = str(len(posts))
    rid = "resp_" + i
    item = items.pop(0) if items else None
    if item is None:
        item = dict(
            type="message",
            id="msg_" + i,
            role="assistant",
            phase="final_answer",
            content=[dict(type="output_text", text="DONE" + i)],
        )
    events = [dict(type="response.created", response=dict(id=rid))]
    if item["type"] == "message":
        events.extend(
            [
                dict(
                    type="response.output_item.added",
                    item=dict(item, content=[]),
                    output_index=0,
                ),
                dict(
                    type="response.output_text.delta",
                    item_id=item["id"],
                    output_index=0,
                    content_index=0,
                    delta="DONE" + i,
                ),
            ]
        )
    events.extend(
        [
            dict(type="response.output_item.done", item=item),
            dict(
                type="response.completed",
                response=dict(id=rid, status="completed", output=[]),
            ),
        ]
    )
    b = "".join(
        "event: " + e["type"] + "\ndata: " + j(e) + "\n\n" for e in events
    ).encode()
    w.write(
        b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\nContent-Length: "
        + str(len(b)).encode()
        + b"\r\n\r\n"
        + b
    )
    await w.drain()
    w.close()


async def wait(fn, t=4):
    for _ in range(int(t * 100)):
        if fn():
            return True
        await a.sleep(0.01)
    return False


async def run():
    global d, items, posts, A, B
    items = []
    posts = []
    with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
        d = Path(tmp).resolve()
        for x in ["home", "work", "tmp"]:
            (d / x).mkdir()
        srv = await a.start_server(provider, "127.0.0.1", 0)
        (d / "home/config.toml").write_text(f"""cli_auth_credentials_store = "file"
model_provider = "fixture"
model = "longrun-local"
check_for_update_on_startup = false
[analytics]
enabled=false
[feedback]
enabled=false
[model_providers.fixture]
name="Fixture"
base_url="http://127.0.0.1:{srv.sockets[0].getsockname()[1]}/v1"
wire_api="responses"
requires_openai_auth=false
request_max_retries=0
stream_max_retries=0
""")
        proc = await a.create_subprocess_exec(
            cli,
            "app-server",
            "--listen",
            "unix://" + str(d / "s"),
            "--forced-login-method",
            "chatgpt",
            cwd=d / "work",
            env=dict(
                PATH="/usr/bin:/bin",
                HOME=str(d),
                CODEX_HOME=str(d / "home"),
                TMPDIR=str(d / "tmp"),
                SHELL="/bin/sh",
                NO_PROXY="127.0.0.1,localhost",
                HTTPS_PROXY="http://127.0.0.1:1",
                HTTP_PROXY="http://127.0.0.1:1",
            ),
            stderr=a.subprocess.DEVNULL,
        )
        try:
            assert await wait((d / "s").exists)
            A = await Client().open()
            B = await Client().open()
            print("validated isolated home and signed-out backend")
            await test()
            await A.sock.close()
            await B.sock.close()
            await a.gather(A.task, B.task, return_exceptions=True)
        finally:
            if proc.returncode is None:
                proc.terminate()
                try:
                    await a.wait_for(proc.wait(), 2)
                except a.TimeoutError:
                    proc.kill()
                    await proc.wait()
            srv.close()
            await srv.wait_closed()


async def start():
    global tid
    r = await A.rpc(
        "thread/start",
        cwd=str(d / "work"),
        sandbox="read-only",
        approvalPolicy="on-request",
        threadSource="fixture",
        modelProvider="fixture",
        model="longrun-local",
    )
    assert r["modelProvider"] == "fixture"
    tid = r["thread"]["id"]


async def turn(c, txt):
    return (
        await c.rpc(
            "turn/start",
            threadId=tid,
            clientUserMessageId=str(uuid.uuid4()),
            input=[dict(type="text", text=txt, text_elements=[])],
            collaborationMode=dict(
                mode="default" if txt == "file" else "plan",
                settings=dict(
                    model="longrun-local",
                    reasoning_effort=None,
                    developer_instructions=None,
                ),
            ),
        )
    )["turn"]["id"]


def question():
    return dict(
        type="function_call",
        call_id="call_" + uuid.uuid4().hex,
        name="request_user_input",
        arguments=j(
            dict(
                questions=[
                    dict(
                        header="Pick",
                        id="q",
                        question="Choose",
                        options=[
                            dict(label=x, description=x) for x in ["Alpha", "Beta"]
                        ],
                    )
                ]
            )
        ),
    )


async def history():
    return (await B.rpc("thread/turns/list", threadId=tid, limit=10, itemsView="full"))[
        "data"
    ]


async def join():
    return await B.rpc("thread/resume", threadId=tid, excludeTurns=True)


def ans(x):
    return dict(answers={"q": dict(answers=[x])})


async def close(c):
    await c.sock.close()
    await a.gather(c.task, return_exceptions=True)


def clear():
    for c in (A, B):
        c.events.clear()


async def end(n):
    assert await wait(lambda: len(A.ev("turn/completed")) == 1)
    await a.sleep(0.04)
    assert (
        len(posts) == n and A.ev("turn/completed")[0]["turn"]["status"] == "completed"
    )


async def approval(kind):
    clear()
    name = "exec_command" if kind == "command" else "apply_patch"
    args = dict(
        cmd="/usr/bin/printf TEST",
        sandbox_permissions="require_escalated",
        justification="Fixture print only",
    )
    item = dict(
        type="function_call", call_id="call_" + kind, name=name, arguments=j(args)
    )
    if kind == "file":
        item = dict(
            type="custom_tool_call",
            name=name,
            call_id="call_file",
            input="*** Begin Patch\n*** Add File: fixture-only.txt\n+fixture\n*** End Patch",
        )
    if kind == "file":
        item = dict(
            type="function_call",
            name="exec_command",
            call_id="call_file",
            arguments=j(
                dict(cmd="apply_patch <<'PATCH'\n" + item["input"] + "\nPATCH")
            ),
        )
    items.append(item)
    n = len(posts)
    await turn(A, kind)
    await wait(lambda: (A.req() and B.req()) or len(posts) > n + 1)
    print(kind, [e["method"] for e in A.req()], [e["method"] for e in B.req()])
    assert len(A.req()) == 1 and A.req() == B.req()
    assert B.req()[0]["method"] == (
        "item/commandExecution/requestApproval"
        if kind == "command"
        else "item/fileChange/requestApproval"
    )
    await B.reply(B.req()[0], dict(decision="decline"))
    assert await wait(lambda: A.ev("serverRequest/resolved"))
    await A.reply(A.req()[0], dict(decision="decline"))
    await end(n + 2)
    print(
        str(posts[-1]["input"][-1])[:240],
        len(A.ev("serverRequest/resolved")),
        len(B.ev("serverRequest/resolved")),
    )
    assert "rejected by user" in posts[-1]["input"][-1]["output"]
    assert (
        len(A.ev("serverRequest/resolved")) == len(B.ev("serverRequest/resolved")) == 1
    )
    assert not list((d / "work").iterdir())


async def pending():
    clear()
    items.append(question())
    turnid = await turn(A, "question")
    assert await wait(A.req)
    assert A.req()[0]["params"]["turnId"] == turnid


async def check():
    assert await wait(B.req)
    assert A.req() == B.req()
    assert A.req()[0]["method"] == "item/tool/requestUserInput"
    return B.req()[0]


async def race(mode, old=None):
    global B
    await pending()
    q = await check()
    n = len(posts)
    if mode == "reconnect":
        await close(B)
        B = await Client().open()
        await join()
        q = await check()
    if old:
        assert old["id"] != q["id"]
        await B.reply(old, ans("Alpha"))
        await a.sleep(0.08)
        assert len(posts) == n and not A.ev("serverRequest/resolved")
    if mode == "sim":
        await a.gather(A.reply(q, ans("Alpha")), B.reply(q, ans("Beta")))
    else:
        first, second = (A, B) if mode == "A" else (B, A)
        await first.reply(q, ans("Alpha" if first == A else "Beta"))
        if mode == "double":
            await first.reply(q, ans("Beta"))
        assert await wait(lambda: second.ev("serverRequest/resolved"))
        await second.reply(q, ans("Beta" if first == A else "Alpha"))
    await end(n + 1)
    for c in (A, B):
        assert c.ev("serverRequest/resolved") == [dict(threadId=tid, requestId=q["id"])]
        assert len(c.ev("turn/completed")) == 1
    out = posts[-1]["input"][-1]
    assert out["call_id"] == q["params"]["itemId"]
    x = json.loads(out["output"])["answers"]["q"]["answers"]
    assert x in (["Alpha"], ["Beta"])
    if mode != "sim":
        assert x == (["Alpha"] if mode == "A" else ["Beta"])
    print(mode, q["id"], x[0], flush=True)
    return q


async def disconnected():
    global B
    await pending()
    q = await check()
    n = len(posts)
    await B.reply(q, ans("Beta"))
    await close(B)
    await end(n + 1)
    assert "Beta" in posts[-1]["input"][-1]["output"]
    B = await Client().open()
    await join()
    await a.sleep(0.1)
    assert not B.req() and len(posts) == n + 1
    print("disconnect after send: Beta, no pending request replay")


async def multiple():
    clear()
    item = question()
    args = json.loads(item["arguments"])
    args["questions"].append(dict(args["questions"][0], id="q2", header="Second"))
    item["arguments"] = j(args)
    items.append(item)
    n = len(posts)
    await turn(A, "multiple")
    assert await wait(A.req)
    q = await check()
    answer = ans("Beta")
    answer["answers"]["q2"] = dict(answers=["Alpha"])
    await B.reply(q, answer)
    await end(n + 2)
    assert json.loads(posts[-1]["input"][-1]["output"]) == answer
    print("two questions: both answers delivered")


async def ordinary():
    # Observational probe: concurrent starts are allowed to merge or be rejected.
    # Exit success does not certify safe concurrent writes.
    clear()
    n = len(posts)
    result = await a.gather(
        turn(A, "desktop"), turn(B, "remote"), return_exceptions=True
    )
    await a.sleep(0.45)
    print(
        "two starts",
        result,
        "posts",
        len(posts) - n,
        "completed",
        len(A.ev("turn/completed")),
    )
    print(
        "latest",
        [
            [
                v.get("content", [{}])[0].get("text")
                for v in t["items"]
                if v["type"] == "userMessage"
            ]
            for t in (await history())[:2]
        ],
    )
    assert not A.req() and not B.req()


async def test():
    await start()
    ids = []
    for i in [1, 2]:
        clear()
        ids.append(await turn(A, "hello" + str(i)))
        await end(i)
        for method in ["item/agentMessage/delta", "turn/completed"]:
            assert len(A.ev(method)) == 1 and not B.ev(method)
    hist = await history()
    assert [t["id"] for t in hist] == ids[::-1]
    for i, t in enumerate(reversed(hist), 1):
        u, v = t["items"]
        assert (
            u["content"][0]["text"] == "hello" + str(i)
            and u["clientId"]
            and v["text"] == "DONE" + str(i)
            and v["phase"] == "final_answer"
        )
    print("P1 2/2 passive P2 0/2")
    await pending()
    status = (await B.rpc("thread/read", threadId=tid, includeTurns=False))["thread"][
        "status"
    ]
    assert "waitingOnUserInput" in status["activeFlags"]
    print("passive", status)
    assert not B.req()
    await join()
    q = await check()
    await B.reply(q, ans("Beta"))
    await end(4)
    assert "Beta" in posts[-1]["input"][-1]["output"]
    assert all(
        len(B.ev(k)) == 1
        for k in ["serverRequest/resolved", "item/agentMessage/delta", "turn/completed"]
    )
    print(
        "joined events",
        [
            (k, len(B.ev(k)))
            for k in [
                "serverRequest/resolved",
                "item/agentMessage/delta",
                "turn/completed",
                "thread/goal/cleared",
            ]
        ],
    )
    await approval("command")
    await approval("file")
    for m in ["A", "B", "double", "reconnect", "stale"] + ["sim"] * 12:
        q = await race(m, q if m == "stale" else None)
    await multiple()
    await disconnected()
    clear()
    n = len(posts)
    follow = await turn(B, "remote-only")
    await end(n + 1)
    history_turn = (await history())[0]
    assert (
        history_turn["id"] == follow
        and history_turn["items"][0]["content"][0]["text"] == "remote-only"
    )
    print("B single follow-up confirmed")
    for i in range(3):
        await ordinary()
    print("unsubscribe", await B.rpc("thread/unsubscribe", threadId=tid))
    await pending()
    await a.sleep(0.15)
    assert not B.req()
    n = len(posts)
    await A.reply(A.req()[0], ans("Alpha"))
    await end(n + 1)
    assert not B.ev("turn/completed")
    print("A continued after B unsubscribe")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions required")
    a.run(a.wait_for(run(), 60))
