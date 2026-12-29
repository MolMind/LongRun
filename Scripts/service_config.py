"""Read the non-secret client routing settings shared with the iOS build."""
from pathlib import Path
import plistlib
import re
import sys

CONFIG = Path(__file__).resolve().parents[1] / "private/ops/client-services.xcconfig"
HOST = "LONGRUN_SERVICE_HOST"
PREFIX = "LONGRUN_SERVICE_PREFIX"
TENANT = "LONGRUN_LEGACY_RELAY_TENANT"


def client_settings(path=CONFIG):
    if not path.exists():
        return {}
    values = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.lstrip().startswith("//"):
            continue
        name, sep, value = line.partition("=")
        name = name.strip()
        if not sep or name not in (HOST, PREFIX, TENANT) or name in values:
            raise ValueError("Unexpected client setting. Keep credentials outside the client config.")
        values[name] = value.strip()
    host, prefix = values.get(HOST, ""), values.get(PREFIX, "")
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.-]*(?::[0-9]{1,5})?", host) or (
            ":" in host and not 1 <= int(host.rsplit(":", 1)[1]) <= 65535):
        raise ValueError("Expected a host with an optional port")
    if not re.fullmatch(r"(?:/[a-zA-Z0-9_-]+)*", prefix):
        raise ValueError("Invalid service path prefix")
    settings = {"LongRunServiceBaseURL": "https://" + host + prefix}
    if TENANT in values:
        if not re.fullmatch(r"[a-zA-Z0-9_.-]{1,128}", values[TENANT]):
            raise ValueError("Invalid relay tenant")
        settings["LongRunLegacyRelayTenant"] = values[TENANT]
    return settings


def service_url():
    url = client_settings().get("LongRunServiceBaseURL")
    if not url:
        raise ValueError("Configure the service host before running release operations")
    return url


def write_plist(source, destination, config=CONFIG):
    info = plistlib.loads(source.read_bytes())
    if {"LongRunServiceBaseURL", "LongRunLegacyRelayTenant"} & info.keys():
        raise ValueError("Do not put service settings in the tracked Info.plist")
    info.update(client_settings(config))
    destination.write_bytes(plistlib.dumps(info, sort_keys=False))


if __name__ == "__main__":
    write_plist(Path(sys.argv[1]), Path(sys.argv[2]))
