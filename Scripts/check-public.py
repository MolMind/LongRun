"""Inspect only the Git index. Never print matched data or read untracked secrets."""
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
PRIVATE_FILE = re.compile(
    r"(^|/)(?:private/|\.env(?:$|\.(?!example$))|auth\.json$|release-target\.json$|client-services\.xcconfig$|"
    r"updates-ed25519$|\.ssh/|id_(?:rsa|ed25519)$|[^/]+\.(?:token|env|pem|key|p8|p12|pfx|mobileprovision|keychain-db)$)", re.I
)
RULES = {
    "private key": re.compile(rb"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----"),
    "credential": re.compile(rb"\b(?:gh[pous]_[\w-]{30,}|github_pat_\w{30,}|sk-[\w-]{25,}|AKIA[A-Z0-9]{16})\b"),
    "server secret": re.compile(rb"LONGRUN_(?:SKIN_(?:KEY|ADMIN)|RELAY_(?:BOOTSTRAP_)?TOKEN|AGENT_(?:SKINS|RELEASES))\s*=\s*[\"']?[\w+/.-]{16,}"),
    "local path": re.compile(rb"/(?:Users/[^/\s]+/|(?:private/)?var/folders/|volume\d+/)"),
    "private network": re.compile(rb"\b(?:192\.168|10\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01]))\.\d{1,3}\.\d{1,3}\b"),
    "signing team": re.compile(rb"DEVELOPMENT_TEAM\s*=\s*[\"']?[A-Z0-9]{10}\b"),
    "service URL": re.compile(
        rb"(?:wss?|https?)://(?!(?:localhost|127\.0\.0\.1|(?:[\w.-]+\.)?example\.(?:com|org|net)|[\w.-]+\.invalid)[:/])"
        rb"[\w.-]+(?::\d+)?/(?:[\w.-]+/)*(?:v1/(?:ws|skins|hosts|invites)|updates)(?:[/\s\"'\x60]|$)", re.I),
}


def staged_files():
    files = subprocess.check_output(["git", "ls-files", "-s", "-z"], cwd=ROOT).split(b"\0")
    with subprocess.Popen(["git", "cat-file", "--batch"], cwd=ROOT,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as reader:
        for entry in filter(None, files):
            meta, name = entry.split(b"\t", 1)
            mode, oid, stage = meta.split()
            if stage != b"0":
                raise SystemExit("Resolve merge conflicts before checking the index")
            if mode == b"160000":
                continue
            reader.stdin.write(oid + b"\n")
            reader.stdin.flush()
            _, kind, size = reader.stdout.readline().split()
            data = reader.stdout.read(int(size))
            if kind != b"blob" or len(data) != int(size) or reader.stdout.read(1) != b"\n":
                raise SystemExit("Could not read staged content")
            yield name.decode("utf-8", "replace"), data


def check():
    errors = 0
    for name, data in staged_files():
        if PRIVATE_FILE.search(name):
            print(f"{name!r}: private file")
            errors += 1
            continue
        if b"\0" in data[:8192]:
            continue
        for number, line in enumerate(data.splitlines(), 1):
            for label, pattern in RULES.items():
                if pattern.search(line):
                    print(f"{name!r}:{number}: {label}")
                    errors += 1
    if not errors:
        print("PASS public repository checks (Git index)")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(check())
