"""Anonymous DMG deliveries and first launches. Only aggregate counts leave the database."""
import asyncio
import hashlib
import json
import os
import re
import secrets
import sqlite3
import time
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import parse_qs

VERSION = r"[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,5}"
ARCHIVE = re.compile(rf"/LongRun/LongRun-({VERSION})\.dmg")
NONCE = re.compile(r"[a-f0-9]{32}")
SOURCES = {"website": "site_install", "other": "other_install", "unknown": "unknown_install"}
COOKIE = "LongRunDownload"


def digest(scope, value):
    # Separate namespaces for random browser, client and retry tokens.
    return hashlib.sha256((scope + ":" + value).encode("ascii")).digest()


def prepare(db, today):
    db.execute("""CREATE TABLE IF NOT EXISTS distribution (
        day TEXT NOT NULL, event TEXT NOT NULL, app TEXT NOT NULL,
        visitor BLOB NOT NULL, receipt BLOB PRIMARY KEY)""")
    db.execute("CREATE INDEX IF NOT EXISTS distribution_day ON distribution(day)")
    db.execute("""CREATE TABLE IF NOT EXISTS partial_downloads (
        visitor BLOB, app TEXT, expires INTEGER, spans TEXT, PRIMARY KEY(visitor,app))""")
    db.execute("CREATE INDEX IF NOT EXISTS partial_expiry ON partial_downloads(expires)")
    cutoff = (today - timedelta(days=89)).isoformat()
    db.execute("DELETE FROM distribution WHERE day < ?", (cutoff,))
    db.execute("DELETE FROM partial_downloads WHERE expires <= ?", (int(time.time()),))


def installed(db, today, row):
    if (set(row) != {"app", "event", "client", "receipt", "source"}
            or row["source"] not in SOURCES
            or not re.fullmatch(VERSION, row["app"])
            or not NONCE.fullmatch(row["client"]) or not NONCE.fullmatch(row["receipt"])):
        raise ValueError("invalid installation report")
    db.execute("""INSERT INTO distribution VALUES(?,?,?,?,?)
        ON CONFLICT(receipt) DO NOTHING""",
        (today.isoformat(), SOURCES[row["source"]], row["app"],
         digest("client", row["client"]), digest("install", row["receipt"])))


def report(db, query):
    args = parse_qs(query, strict_parsing=True, max_num_fields=3) if query else {}
    if args.keys() - {"from", "to", "app"} or any(len(v) != 1 for v in args.values()):
        raise ValueError("invalid metrics filters")
    start = date.fromisoformat(args.get("from", ["0001-01-01"])[0])
    end = date.fromisoformat(args.get("to", ["9999-12-31"])[0])
    app = args.get("app", [""])[0]
    if end < start or (app and not re.fullmatch(r"dev|" + VERSION, app)):
        raise ValueError("invalid metrics filters")
    where = "WHERE day BETWEEN ? AND ? AND (? = '' OR app = ?)"
    params = (start.isoformat(), end.isoformat(), app, app)
    apps = [r[0] for r in db.execute("SELECT app FROM counts UNION SELECT app FROM distribution")]
    rows = [dict(r) for r in db.execute(f"""SELECT *,NULL AS 'unique' FROM counts {where}
        UNION ALL SELECT day,event,app,'',0,COUNT(*),COUNT(DISTINCT visitor) FROM distribution {where}
        GROUP BY day,event,app ORDER BY day DESC,total DESC,event,app""", params * 2)]
    for row in rows:
        if row["unique"] is None:
            del row["unique"]
    # Never sum daily or per-release distinct counts for the selected range.
    totals = {r[0]: dict(total=r[1], unique=r[2]) for r in db.execute(
        f"""SELECT event,COUNT(*),COUNT(DISTINCT visitor) FROM distribution {where} GROUP BY event
        UNION ALL SELECT 'all_installs',COUNT(*),COUNT(DISTINCT visitor)
        FROM distribution {where} AND event != 'download'""", params * 2)}
    return dict(rows=rows, distribution=totals, apps=apps)


def delivered(database, app, browser, start, end, size):
    """Merge completed byte intervals for resumed downloads of immutable versions."""
    visitor = digest("browser", browser)
    today = datetime.now(timezone.utc).date()
    db = sqlite3.connect(database)
    try:
        with db:
            db.execute("BEGIN IMMEDIATE")
            prepare(db, today)
            if start != 0 or end != size:
                saved = db.execute("SELECT spans FROM partial_downloads WHERE visitor=? AND app=?",
                                   (visitor, app)).fetchone()
                spans = json.loads(saved[0]) if saved else []
                spans.append([start, end])
                merged = []
                for a, b in sorted(spans):
                    if merged and merged[-1][1] >= a:
                        merged[-1][1] = max(merged[-1][1], b)
                    else:
                        merged.append([a, b])
                if merged != [[0, size]]:
                    db.execute("INSERT OR REPLACE INTO partial_downloads VALUES(?,?,?,?)",
                               (visitor, app, int(time.time()) + 86400, json.dumps(merged[:128])))
                    return
            db.execute("DELETE FROM partial_downloads WHERE visitor=? AND app=?", (visitor, app))
            db.execute("INSERT INTO distribution VALUES(?,?,?,?,?)",
                       (today.isoformat(), "download", app, visitor, secrets.token_bytes(32)))
    finally:
        db.close()


def interval(value, size):
    # Ignore unsupported or multipart ranges and send the whole representation.
    m = re.fullmatch(r"bytes=([0-9]{0,16})-([0-9]{0,16})", value)
    if not m or not any(m.groups()):
        return 0, size, False
    a, b = m.groups()
    if not a:
        return max(0, size - int(b)), size, True
    return int(a), min(size, int(b) + 1) if b else size, True


def open_archive(directory, name):
    target = Path(directory) / name
    if target.is_symlink() or not target.is_file():
        raise FileNotFoundError
    return target.open("rb")


async def download(directory, database, method, match, headers, writer):
    """Serve only versioned website DMGs. The updater uses a separate static URL."""
    app = match[1]
    name = "LongRun-" + app + ".dmg"
    try:
        file = await asyncio.to_thread(open_archive, directory, name)
    except OSError:
        writer.write(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        await writer.drain()
        return
    with file:
        size = os.fstat(file.fileno()).st_size
        start, end, partial = interval(headers.get("range", "") if method == "GET" else "", size)
        if start >= end:
            writer.write((f"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{size}\r\n"
                          "Content-Length: 0\r\nConnection: close\r\n\r\n").encode())
            await writer.drain()
            return
        lines = [
            "HTTP/1.1 206 Partial Content" if partial else "HTTP/1.1 200 OK",
            "Content-Type: application/x-apple-diskimage",
            f'Content-Disposition: attachment; filename="{name}"',
            f"Content-Length: {end - start}", "Accept-Ranges: bytes",
            "Cache-Control: private, no-store", "X-Content-Type-Options: nosniff", "Connection: close",
        ]
        if partial:
            lines.append(f"Content-Range: bytes {start}-{end - 1}/{size}")
        track = (method == "GET" and headers.get("dnt") != "1" and headers.get("sec-gpc") != "1"
                 and "prefetch" not in (headers.get("purpose", "") + headers.get("sec-purpose", "")).lower())
        if track:
            cookie = re.search(rf"(?:^|;\s*){COOKIE}=([a-f0-9]{{32}})(?:;|$)", headers.get("cookie", ""))
            browser = cookie[1] if cookie else secrets.token_hex(16)
            if not cookie:
                lines.append(f"Set-Cookie: {COOKIE}={browser}; Max-Age=7776000; Path=/LongRun/; Secure; HttpOnly; SameSite=Lax")
        writer.write(("\r\n".join(lines) + "\r\n\r\n").encode("ascii"))
        await writer.drain()
        if method == "HEAD":
            return
        try:
            sent = await asyncio.wait_for(
                asyncio.get_running_loop().sendfile(writer.transport, file, offset=start, count=end - start), 600)
            await writer.drain()
        except (OSError, asyncio.TimeoutError, RuntimeError):
            return
    if track and sent == end - start and not writer.is_closing():
        try:
            await asyncio.to_thread(delivered, database, app, browser, start, end, size)
        except sqlite3.Error:
            # A metrics outage must never corrupt the download or send a second response.
            print("LongRun download statistics unavailable", flush=True)
