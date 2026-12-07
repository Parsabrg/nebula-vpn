#!/usr/bin/env python3
"""Applies one protocol change asked for in the admin panel (root).

The agent (services/vpn-agent, api/v1_protocols.py) leaves request.json in
/var/lib/nebula/configure; nebula-configure.path starts this. It checks the
request again -- names from a fixed list, ports as numbers -- and runs
`install.sh --configure` with an environment it builds itself, as an
administrator would over SSH. result.json tells the agent how it went.

Stdlib only; run as `python3 -I`.
"""

import json
import os
import re
import stat
import subprocess
import sys
import time
from pathlib import Path

FOLDER = Path("/var/lib/nebula/configure")
REPO = Path(__file__).resolve().parents[2]
LOG = Path("/var/log/nebula-configure.log")
# Short name -> how many ports it takes (VMess and REALITY: the port and the next).
PROTOCOLS = {
    "grpc": 1, "ws": 1, "tcp": 1, "hysteria": 1, "ss2022": 1,
    "vlessenc": 1, "vmess": 2, "reality": 2,
}  # fmt: skip
UDP_ONLY = {"hysteria"}
BOTH = {"ss2022"}
# Never a protocol's port: moving a protocol off one later removes its
# firewall rule. SSH's own ports are added from sshd.
RESERVED = {22, 53, 80, 8444, 8446, 9443}
JOB = re.compile(r"[0-9a-f]{32}")
HOP = re.compile(r"([0-9]{4,5})-([0-9]{4,5})")
# NEBULA_TLS_PQ: post-quantum key exchange in nginx.
TLS_PQ = ("auto", "on", "off")


class Refused(ValueError):
    pass


def _port(value: object) -> int:
    if type(value) is not int or not 1 <= value <= 65535:  # bool is an int
        raise Refused("a port is not a number from 1 to 65535")
    return value


def ssh_ports() -> set[int]:
    try:
        out = subprocess.run(
            ["/usr/sbin/sshd", "-T"], capture_output=True, text=True, timeout=10, check=False
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return set()
    return {int(m) for m in re.findall(r"(?m)^port ([0-9]+)$", out)}


def check(raw: object, reserved: set[int]) -> dict[str, object]:
    """The request as the installer gets it, or Refused."""

    fields = {"job", "protocols", "wg_port", "hop"}
    if not isinstance(raw, dict) or set(raw) not in (fields, fields | {"tls_pq"}):
        raise Refused("the request has the wrong fields")
    tls_pq = raw.get("tls_pq")
    if tls_pq is not None and tls_pq not in TLS_PQ:
        raise Refused("the TLS key exchange setting is not auto, on or off")
    job, protocols, hop = raw["job"], raw["protocols"], raw["hop"]
    if not isinstance(job, str) or not JOB.fullmatch(job):
        raise Refused("the job id is malformed")
    if not isinstance(protocols, dict) or not set(protocols) <= set(PROTOCOLS):
        raise Refused("an unknown protocol")
    wg = _port(raw["wg_port"])
    tcp: list[int] = []
    udp: list[int] = [wg]
    for name, value in protocols.items():
        port = _port(value)
        ports = [port + i for i in range(PROTOCOLS[name])]
        if ports[-1] > 65535:
            raise Refused(f"{name} needs the port after {port} too")
        if name not in UDP_ONLY:
            tcp.extend(ports)
        if name in UDP_ONLY or name in BOTH:
            udp.extend(ports)
    if len(tcp) != len(set(tcp)) or len(udp) != len(set(udp)):
        raise Refused("two protocols on one port")
    taken = (set(tcp) | set(udp)) & reserved
    if taken:
        raise Refused(f"port {min(taken)} is kept for the server itself")
    # TCP 443 is nginx's (the panel and XHTTP); Hysteria2 may have UDP 443.
    if 443 in tcp:
        raise Refused("TCP 443 is nginx's")
    if not isinstance(hop, str):
        raise Refused("the hop range is malformed")
    if hop:
        match = HOP.fullmatch(hop)
        if not match:
            raise Refused("the hop range is malformed")
        low, high = int(match[1]), int(match[2])
        if not 1024 <= low < high <= 65535:
            raise Refused("the hop range is not low-high within 1024-65535")
        if any(low <= p <= high for p in udp):
            raise Refused("a UDP port is inside the hop range")
    checked: dict[str, object] = {
        "job": job,
        "protocols": dict(protocols),
        "wg_port": wg,
        "hop": hop,
    }
    if tls_pq is not None:
        checked["tls_pq"] = tls_pq
    return checked


def environment(request: dict[str, object], codes_file: Path) -> dict[str, str]:
    protocols: dict[str, int] = request["protocols"]  # type: ignore[assignment]
    env = {
        "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "LANG": "C.UTF-8",
        # Docker and the installer's helpers look for root's own settings.
        "HOME": "/root",
        "NEBULA_ASSUME_YES": "1",
        # None on: the installer's word for it (empty would ask).
        "NEBULA_PROTOCOLS": " ".join(sorted(protocols)) or "none",
        "NEBULA_WG_LISTEN_PORT": str(request["wg_port"]),
        # Always given: empty removes the range.
        "NEBULA_XRAY_HYSTERIA_HOP_PORTS": str(request["hop"]),
        "NEBULA_CODES_FILE": str(codes_file),
    }
    for name, port in protocols.items():
        env[f"NEBULA_XRAY_{name.upper()}_PORT"] = str(port)
    if "tls_pq" in request:
        env["NEBULA_TLS_PQ"] = str(request["tls_pq"])
    return env


def write_result(body: dict[str, object]) -> None:
    """Root writes, the agent's group reads (the folder is setgid)."""

    temporary = FOLDER / f".result.{os.getpid()}.tmp"
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o640)
    with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
        json.dump(body, handle)
    os.chmod(temporary, 0o640)
    os.replace(temporary, FOLDER / "result.json")


def read_request(path: Path) -> object:
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        if not stat.S_ISREG(os.fstat(descriptor).st_mode):
            raise Refused("the request is not a file")
        data = os.read(descriptor, 4097)
    finally:
        os.close(descriptor)
    if len(data) > 4096:
        raise Refused("the request is too long")
    return json.loads(data.decode("utf-8"))


def last_error(log: str) -> str:
    """The installer's own `error:` line, the only part of its output passed on."""

    lines = [line for line in log.splitlines() if line.startswith("error: ")]
    reason = (
        lines[-1][len("error: ") :]
        if lines
        else "the installer stopped; see /var/log/nebula-configure.log"
    )
    return re.sub(r"[^\x20-\x7e]", "", reason)[:300]


def main() -> int:
    path = FOLDER / "request.json"
    codes_file = FOLDER / "codes.root"
    started = int(time.time())
    try:
        try:
            raw = read_request(path)
        except FileNotFoundError:
            return 0
        except (OSError, ValueError) as error:  # ValueError: Refused, bad JSON
            write_result(
                {"job": None, "state": "failed", "reason": str(error)[:300], "finished_at": started}
            )
            return 1
        job = raw.get("job") if isinstance(raw, dict) else None
        job = job if isinstance(job, str) and JOB.fullmatch(job) else None
        try:
            request = check(raw, RESERVED | ssh_ports())
        except Refused as error:
            write_result(
                {"job": job, "state": "failed", "reason": str(error), "finished_at": started}
            )
            return 1
        # Before the request goes: the agent takes no second one meanwhile.
        write_result({"job": job, "state": "running", "started_at": started})
    finally:
        # Gone whatever happened, or the path unit starts this again at once.
        path.unlink(missing_ok=True)

    codes_file.unlink(missing_ok=True)
    with LOG.open("a", encoding="utf-8") as log:
        os.chmod(LOG, 0o600)
        log.write(f"\n=== {time.strftime('%Y-%m-%d %H:%M:%S')} job {job}\n")
        log.flush()
        completed = subprocess.run(  # noqa: S603 - the installer, fixed args, built env
            ["/bin/bash", str(REPO / "install.sh"), "--configure"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            env=environment(request, codes_file),
            cwd="/",
            text=True,
            errors="replace",
            check=False,
        )
        log.write(completed.stdout)
    enabled: list[str] = []
    disabled: list[str] = []
    try:
        for line in codes_file.read_text(encoding="utf-8").splitlines():
            kind, _, rest = line.partition(" ")
            codes = [c for c in rest.split() if re.fullmatch(r"[a-z0-9-]{1,64}", c)]
            (enabled if kind == "enable" else disabled if kind == "disable" else []).extend(codes)
        codes_file.unlink()
    except OSError:
        pass
    body: dict[str, object] = {
        "job": job,
        "started_at": started,
        "finished_at": int(time.time()),
        "enabled": enabled,
        "disabled": disabled,
    }
    if completed.returncode == 0:
        body["state"] = "done"
    else:
        body |= {"state": "failed", "reason": last_error(completed.stdout)}
    write_result(body)
    return completed.returncode


if __name__ == "__main__":
    sys.exit(main())
