"""A stranger without a key must not be able to use the server."""

import json
from datetime import datetime, timedelta
from pathlib import Path

from nebula_agent import security_check as sc


def test_reality_fallback_must_be_blocked_not_throttled(tmp_path: Path) -> None:
    reality: dict[str, object] = {"dest": "www.example.com:443"}
    config = {
        "inbounds": [{"tag": "r", "port": 8456, "streamSettings": {"realitySettings": reality}}]
    }
    xray = tmp_path / "config.json"

    def found(limit: object) -> int:
        if limit is not None:
            reality["limitFallbackUpload"] = reality["limitFallbackDownload"] = limit
        xray.write_text(json.dumps(config))
        return len(sc.check_open_doors((xray,), ()))

    assert found(None) == 1
    # The old throttle: 32 KB through, then 1 B/s.
    assert found({"afterBytes": 32768, "bytesPerSec": 1, "burstBytesPerSec": 1}) == 1
    # bytesPerSec 0 turns the limit off.
    assert found({"afterBytes": 0, "bytesPerSec": 0}) == 1
    assert found({"afterBytes": 0, "bytesPerSec": 1, "burstBytesPerSec": 1}) == 0


def test_proxy_masquerade_is_reported(tmp_path: Path) -> None:
    (tmp_path / "a.yaml").write_text(
        "listen: :443\nmasquerade:\n  type: proxy\n  proxy:\n    url: x\n"
    )
    (tmp_path / "b.yaml").write_text("masquerade:\n  type: string\n  string:\n    content: x\n")
    found = sc.check_open_doors((), (tmp_path,))
    assert [f.summary for f in found] == [
        f"Hysteria2 masquerade proxies a real site ({tmp_path / 'a.yaml'})"
    ]


def test_interface_bytes_skips_loopback_and_tunnels() -> None:
    dev = (
        "h1\nh2\n"
        "    lo: 100 0 0 0 0 0 0 0 100 0 0 0 0 0 0 0\n"
        "  eth0: 10 0 0 0 0 0 0 0 20 0 0 0 0 0 0 0\n"
        "   wg0: 5 0 0 0 0 0 0 0 5 0 0 0 0 0 0 0\n"
    )
    assert sc.interface_bytes(dev) == 30


def test_traffic_surge_alerts_and_reboot_starts_over(tmp_path: Path) -> None:
    state = tmp_path / "traffic.state"
    start = datetime(2026, 12, 1)
    assert sc.check_traffic(state, start, 300, 0) == []
    assert sc.check_traffic(state, start + timedelta(hours=2), 300, 10 * 10**9) == []  # 120/day
    assert sc.check_traffic(state, start + timedelta(hours=4), 300, 100 * 10**9)  # 600/day
    assert sc.check_traffic(state, start + timedelta(hours=5), 300, 1) == []  # counter reset
    assert sc.check_traffic(state, start + timedelta(hours=9), 0, 10**15) == []  # off


def test_masquerade_type_reads_only_its_own_block() -> None:
    other = "auth:\n  type: proxy\nmasquerade:\n  type: string\n"
    assert sc.proxying_masquerade(other, "x") == []
    quoted = 'masquerade: # decoy\n  type: "proxy" # yes\n'
    assert sc.proxying_masquerade(quoted, "x")
