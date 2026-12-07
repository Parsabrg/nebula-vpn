"""Checks that a stranger cannot use this server, run with the health check.

A REALITY inbound without fallback limits hands every connection without a
user's key to its camouflage site, unlimited, and a Hysteria2 masquerade of
type proxy does the same for its site: anyone can spend this server's
traffic, and nothing that counts users sees it. These checks make each of
those a mailed problem instead of a bill: a config that opens such a door,
SSH that accepts passwords, and a server moving far more than it should.
"""

from __future__ import annotations

import json
import subprocess
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path

# Nebula's own, and a hand-made Xray or Hysteria beside it, if any.
XRAY_CONFIGS = (Path("/etc/nebula/xray/config.json"), Path("/usr/local/etc/xray/config.json"))
HYSTERIA_DIRS = (Path("/etc/nebula/hysteria"), Path("/etc/hysteria"))


@dataclass(frozen=True)
class Finding:
    summary: str
    detail: str


_LIMIT_KEYS = ("limitFallbackUpload", "limitFallbackDownload")


def _blocks(limit: object) -> bool:
    """A fallback limit that lets a stranger through nothing: 1 B/s from byte 0."""

    if not isinstance(limit, dict):
        return False
    after, rate = limit.get("afterBytes", 0), limit.get("bytesPerSec", 0)
    burst = limit.get("burstBytesPerSec", 0)
    return after == 0 and rate == 1 and burst in (0, 1)


def open_reality_fallbacks(config: dict[str, object], source: str) -> list[Finding]:
    """REALITY inbounds that let a key-less connection reach dest."""

    found: list[Finding] = []
    inbounds = config.get("inbounds")
    for inbound in inbounds if isinstance(inbounds, list) else []:
        stream = inbound.get("streamSettings") if isinstance(inbound, dict) else None
        reality = stream.get("realitySettings") if isinstance(stream, dict) else None
        if not isinstance(reality, dict):
            continue
        if all(_blocks(reality.get(key)) for key in _LIMIT_KEYS):
            continue
        found.append(
            Finding(
                f"REALITY port {inbound.get('port')} is an open proxy ({source})",
                f"Inbound {inbound.get('tag')} hands every connection without a user's key "
                f"to {reality.get('dest') or reality.get('target')}: anyone can use this server's "
                "traffic. Set limitFallbackUpload and limitFallbackDownload to "
                "afterBytes 0, bytesPerSec 1.",
            )
        )
    return found


def _masquerade_type(text: str) -> str | None:
    """The `type` under the top-level `masquerade:` block, if any."""

    inside = False
    for line in text.splitlines():
        if line and not line[0].isspace():
            inside = line.split("#", 1)[0].rstrip() == "masquerade:"
        elif inside and line.strip().startswith("type:"):
            return line.split(":", 1)[1].split("#", 1)[0].strip().strip("\"'")
    return None


def proxying_masquerade(text: str, source: str) -> list[Finding]:
    if _masquerade_type(text) != "proxy":
        return []
    return [
        Finding(
            f"Hysteria2 masquerade proxies a real site ({source})",
            "A connection without a password is proxied to that site: anyone can download "
            "through this server. Use masquerade type string.",
        )
    ]


def check_open_doors(
    xray_configs: tuple[Path, ...] = XRAY_CONFIGS,
    hysteria_dirs: tuple[Path, ...] = HYSTERIA_DIRS,
) -> list[Finding]:
    found: list[Finding] = []
    for path in xray_configs:
        try:
            config = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            continue
        except (OSError, ValueError) as error:
            found.append(Finding(f"{path} could not be checked", str(error)))
            continue
        if isinstance(config, dict):
            found.extend(open_reality_fallbacks(config, str(path)))
    for directory in hysteria_dirs:
        for path in sorted(directory.glob("*.yaml")) if directory.is_dir() else []:
            try:
                found.extend(proxying_masquerade(path.read_text(encoding="utf-8"), str(path)))
            except OSError as error:
                found.append(Finding(f"{path} could not be checked", str(error)))
    return found


def check_ssh_passwords() -> list[Finding]:
    try:
        result = subprocess.run(
            ["/usr/sbin/sshd", "-T"], capture_output=True, text=True, timeout=15, check=False
        )
    except (OSError, subprocess.TimeoutExpired):
        return []
    if result.returncode != 0:
        return []  # no /run/sshd (socket-activated); not worth a false alarm
    settings = dict(line.split(" ", 1) for line in result.stdout.splitlines() if " " in line)
    if settings.get("passwordauthentication") == "yes":
        return [
            Finding(
                "SSH accepts passwords",
                "Anyone can try to guess the password, root's included when "
                f"PermitRootLogin is {settings.get('permitrootlogin')}. Log in with a key and "
                "set PasswordAuthentication no.",
            )
        ]
    return []


def interface_bytes(proc_net_dev: str) -> int:
    """Received plus sent on every interface but loopback and tunnels'."""

    total = 0
    for line in proc_net_dev.splitlines()[2:]:
        name, _, rest = line.partition(":")
        name = name.strip()
        if not rest or name == "lo" or name.startswith(("wg", "nebula", "docker", "br-", "veth")):
            continue
        fields = rest.split()
        total += int(fields[0]) + int(fields[8])
    return total


def check_traffic(
    state_file: Path, now: datetime, limit_gb_per_day: int, current_bytes: int
) -> list[Finding]:
    """This server's traffic over the last day, from samples kept in
    state_file; a counter that went back (a reboot) starts over."""

    if limit_gb_per_day <= 0:
        return []
    try:
        samples = [
            (datetime.fromisoformat(at), int(value))
            for at, value in json.loads(state_file.read_text(encoding="utf-8"))
        ]
    except (OSError, ValueError, TypeError):
        samples = []
    if samples and current_bytes < samples[-1][1]:
        samples = []
    samples.append((now, current_bytes))
    samples = [(at, value) for at, value in samples if now - at <= timedelta(hours=25)]
    try:
        state_file.parent.mkdir(parents=True, exist_ok=True)
        state_file.write_text(
            json.dumps([(at.isoformat(), value) for at, value in samples]), encoding="utf-8"
        )
    except OSError:
        pass
    oldest_at, oldest = samples[0]
    span = now - oldest_at
    if span < timedelta(hours=1):
        return []
    per_day = (current_bytes - oldest) * (timedelta(days=1) / span) / 1e9
    if per_day <= limit_gb_per_day:
        return []
    return [
        Finding(
            f"this server moves {per_day:.0f} GB a day (limit {limit_gb_per_day})",
            f"{(current_bytes - oldest) / 1e9:.0f} GB in and out over the last "
            f"{span.total_seconds() / 3600:.0f} hours. If the users do not account for it, "
            "something is using this server: check who is connected before the bill does.",
        )
    ]
