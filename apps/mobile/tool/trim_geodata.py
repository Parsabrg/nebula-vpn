"""Cuts Xray's geoip.dat and geosite.dat down to the entries the app uses.

The full files are 26 MB and list every country and category; the app's
routing names only geoip:ir, geoip:private and geosite:category-ir
(lib/core/xray/), and the desktop DNS tunnel reads geoip IR. Everything else
was carried in every build for nothing.

    python tool/trim_geodata.py <dir or .aar> ...   # trims in place
    python tool/trim_geodata.py --update-iran       # refreshes tool/iran_rules
    python tool/trim_geodata.py --selftest

Iran's entries (geoip:ir, geosite:category-ir) come from
Chocolate4U/Iran-v2ray-rules (GPL-3.0), not from Xray's own files: it lists
Iranian sites by the thousand, where v2fly's held a few hundred. Its own
category-ir leaves out sites that do not answer from abroad, and with them
well-known ones that answer only in Iran, so its full list, `ir`, is kept
under that name; its geoip:ir adds Iran's CDNs (ArvanCloud,
Derak, IranServer, ParsPack) and messengers. It publishes daily and keeps a
week of releases, so the cut entries are kept in tool/iran_rules and
refreshed with --update-iran (checked against the release's own SHA-256).

Both files are protobuf lists: field 1 repeated, each entry a message whose
field 1 is its code (GeoIPList/GeoIP, GeoSiteList/GeoSite). A code the app
needs and the file lacks stops the build.
"""

from __future__ import annotations

import hashlib
import io
import json
import sys
import urllib.request
import zipfile
from pathlib import Path

KEEP = {
    "geoip.dat": {"IR", "PRIVATE"},
    "geosite.dat": {"CATEGORY-IR"},
}

IRAN_RULES = Path(__file__).resolve().parent / "iran_rules"
IRAN_REPO = "Chocolate4U/Iran-v2ray-rules"
# Our file: (their file, the code taken from it, the code it is kept under).
IRAN_FILES = {
    "geoip.dat": ("geoip-lite.dat", "IR", "IR"),
    "geosite.dat": ("geosite-lite.dat", "IR", "CATEGORY-IR"),
}


def _varint(data: bytes, at: int) -> tuple[int, int]:
    value = shift = 0
    while True:
        byte = data[at]
        at += 1
        value |= (byte & 0x7F) << shift
        if byte < 0x80:
            return value, at
        shift += 7


def _field(payload: bytes) -> bytes:
    """[payload] as a length-delimited field 1."""
    length, size = b"", len(payload)
    while size > 0x7F:
        length += bytes([size & 0x7F | 0x80])
        size >>= 7
    return b"\x0a" + length + bytes([size]) + payload


def _recoded(raw: bytes, code: str) -> bytes:
    """An entry of [_entries] under another code."""
    _, at = _varint(raw, 1)
    length, start = _varint(raw, at + 1)
    return _field(_field(code.encode()) + raw[start + length:])


def _entries(data: bytes):
    """(code, raw field bytes) for each top-level field-1 entry."""
    at = 0
    while at < len(data):
        start = at
        key, at = _varint(data, at)
        if key != 0x0A:  # field 1, length-delimited
            raise ValueError(f"unexpected field key {key} at {start}")
        length, at = _varint(data, at)
        body = data[at: at + length]
        at += length
        inner_key, inner_at = _varint(body, 0)
        if inner_key != 0x0A:
            raise ValueError("entry without a code")
        code_length, inner_at = _varint(body, inner_at)
        code = body[inner_at: inner_at + code_length].decode().upper()
        yield code, data[start:at]


def trim(name: str, data: bytes, iran: bytes = b"") -> bytes:
    """[data] cut to KEEP, with [iran]'s entries in place of Xray's own."""
    keep = KEEP[name]
    kept = {code: raw for code, raw in _entries(data) if code in keep}
    kept.update({code: raw for code, raw in _entries(iran) if code in keep})
    missing = keep - kept.keys()
    if missing:
        raise SystemExit(f"{name} has no {', '.join(sorted(missing))}")
    return b"".join(kept[code] for code in sorted(kept))


def trim_path(path: Path) -> None:
    if path.suffix == ".aar":
        with zipfile.ZipFile(path) as src:
            items = [(info, src.read(info)) for info in src.infolist()]
        out = io.BytesIO()
        with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as dst:
            for info, data in items:
                name = info.filename.rsplit("/", 1)[-1]
                if info.filename.startswith("assets/") and name in KEEP:
                    before = len(data)
                    data = trim(name, data, _iran(name))
                    print(f"  {path.name}:{info.filename} {before} -> {len(data)} bytes")
                dst.writestr(info, data)
        path.write_bytes(out.getvalue())
        return
    for name in KEEP:
        file = path / name
        before = file.stat().st_size
        file.write_bytes(trim(name, file.read_bytes(), _iran(name)))
        print(f"  {file} {before} -> {file.stat().st_size} bytes")


def _iran(name: str) -> bytes:
    return (IRAN_RULES / name).read_bytes()


def update_iran() -> None:
    """Takes the Iran entries from the latest release, digest checked."""
    def get(url: str) -> bytes:
        with urllib.request.urlopen(url, timeout=60) as response:
            return response.read()

    tag = json.loads(get(f"https://api.github.com/repos/{IRAN_REPO}/releases/latest"))["tag_name"]
    base = f"https://github.com/{IRAN_REPO}/releases/download/{tag}"
    IRAN_RULES.mkdir(exist_ok=True)
    for name, (theirs, code, ours) in IRAN_FILES.items():
        data = get(f"{base}/{theirs}")
        expected = get(f"{base}/{theirs}.sha256sum").split()[0].decode()
        if hashlib.sha256(data).hexdigest() != expected:
            raise SystemExit(f"{theirs} of {tag} does not match its SHA-256")
        raw = dict(_entries(data)).get(code)
        if raw is None:
            raise SystemExit(f"{theirs} of {tag} has no {code}")
        cut = _recoded(raw, ours)
        (IRAN_RULES / name).write_bytes(cut)
        print(f"  {name}: {ours} from {theirs} ({len(cut)} bytes)")
    (IRAN_RULES / "RELEASE").write_text(f"{IRAN_REPO} {tag}\n", encoding="ascii")


def _selftest() -> None:
    def entry(code: str, payload: bytes) -> bytes:
        body = b"\x0a" + bytes([len(code)]) + code.encode() + payload
        return b"\x0a" + bytes([len(body)]) + body

    data = entry("CN", b"\x12\x02xy") + entry("ir", b"\x12\x01z") + entry("PRIVATE", b"")
    assert trim("geoip.dat", data) == entry("ir", b"\x12\x01z") + entry("PRIVATE", b"")
    # Iran's entries replace Xray's own; nothing else is taken from them.
    iran = entry("IR", b"\x12\x01w") + entry("CN", b"")
    assert trim("geoip.dat", data, iran) == entry("IR", b"\x12\x01w") + entry("PRIVATE", b"")
    try:
        trim("geosite.dat", data)
    except SystemExit as missing:
        assert "CATEGORY-IR" in str(missing)
    else:
        raise AssertionError("a missing code must stop the build")
    long = _field(_field(b"IR") + b"\x12\x01w" * 200)
    [(code, raw)] = _entries(_recoded(long, "CATEGORY-IR"))
    assert code == "CATEGORY-IR" and raw.endswith(b"\x12\x01w" * 200)
    assert len(raw) == len(long) + 9
    print("selftest ok")


if __name__ == "__main__":
    if sys.argv[1:] == ["--selftest"]:
        _selftest()
    elif sys.argv[1:] == ["--update-iran"]:
        update_iran()
    else:
        for argument in sys.argv[1:]:
            trim_path(Path(argument))
