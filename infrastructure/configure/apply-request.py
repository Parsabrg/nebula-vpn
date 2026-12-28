#!/usr/bin/env python3
"""Applies one change asked for in the admin panel (root): protocols, the
resolver's upstreams, who may open the panel (NEBULA_ADMIN_ALLOW), or the
admin email (NEBULA_ADMIN_EMAIL: certbot's contact and the installer's
answer).

The agent (services/vpn-agent, api/v1_protocols.py) leaves request.json in
/var/lib/nebula/configure; nebula-configure.path starts this. It checks the
request again -- names from a fixed list, ports as numbers, upstreams as
addresses -- and for protocols runs `install.sh --configure` with an
environment it builds itself, as an administrator would over SSH; upstreams
it writes to dns.env and restarts the resolver. result.json tells the agent
how it went.

Stdlib only; run as `python3 -I`.
"""

import ipaddress
import json
import os
import re
import socket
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
DNS_ENV = Path("/etc/nebula/dns.env")
# A dnsproxy upstream by address (no lookup first, which inside Iran is
# forged): scheme, address, port, and a path for DNS over HTTPS. Kept in step
# with the agent's (api/v1_protocols.py).
UPSTREAM = re.compile(
    r"(?:(https|h3|tls|quic|tcp|udp)://)?"
    r"([0-9.]+|\[[0-9a-fA-F:.]+\])(?::([0-9]{1,5}))?(/[A-Za-z0-9._~/-]*)?"
)
MAX_UPSTREAMS = 8
# The first server's panel and admin API: who may open them (install.sh
# writes the same file from NEBULA_ADMIN_ALLOW, and keeps the answer).
ALLOW_SNIPPET = Path("/etc/nginx/snippets/nebula-admin-allow.conf")
INSTALL_CONF = Path("/etc/nebula/install.conf")
MAX_NETWORKS = 32
# An address certbot and the installer both take as it is: no quoting needed.
EMAIL = re.compile(
    r"[A-Za-z0-9_][A-Za-z0-9._%+-]{0,63}@[A-Za-z0-9-]{1,63}(?:\.[A-Za-z0-9-]{1,63})+"
)
LETSENCRYPT_ACCOUNTS = Path("/etc/letsencrypt/accounts")
# NEBULA_TLS_PQ: post-quantum key exchange in nginx.
TLS_PQ = ("auto", "on", "off")
# NEBULA_BBR: TCP congestion control.
BBR = ("on", "off")
# NEBULA_CDN_NAME: a joined server's own name at a CDN.
NAME = re.compile(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}")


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


def upstream_problem(upstream: object) -> str | None:
    """Why this is not an upstream by address, or None."""

    match = UPSTREAM.fullmatch(upstream) if isinstance(upstream, str) else None
    if match is None:
        return "an upstream is not scheme://address[:port][/path]"
    scheme, address, port, path = match.groups()
    try:
        ipaddress.ip_address(address.strip("[]"))
    except ValueError:
        return f"{address} is not an IP address"
    if address.startswith("[") != (":" in address):
        return "an IPv6 address goes in brackets"
    if port is not None and not 1 <= int(port) <= 65535:
        return f"{port} is not a port"
    if (path is not None) != (scheme in ("https", "h3")):
        return "a path goes with https:// and h3:// only, and they need one"
    return None


def check_dns(raw: dict[str, object]) -> dict[str, object]:
    upstreams = raw["dns"]
    if not isinstance(upstreams, list) or not 1 <= len(upstreams) <= MAX_UPSTREAMS:
        raise Refused(f"from 1 to {MAX_UPSTREAMS} upstreams")
    for upstream in upstreams:
        reason = upstream_problem(upstream)
        if reason:
            raise Refused(reason)
    if len(set(upstreams)) != len(upstreams):
        raise Refused("an upstream is listed twice")
    return {"job": raw["job"], "dns": list(upstreams)}


def allow_list(value: object) -> str:
    """ "any", or the networks as nginx will get them, comma separated."""

    if not isinstance(value, str) or len(value) > 2000:
        raise Refused("the address list is malformed")
    if value == "any":
        return value
    parts = [p.strip() for p in value.split(",") if p.strip()]
    if not 1 <= len(parts) <= MAX_NETWORKS:
        raise Refused(f"from 1 to {MAX_NETWORKS} addresses or ranges, or any")
    try:
        return ",".join(str(ipaddress.ip_network(p, strict=False)) for p in parts)
    except ValueError as error:
        raise Refused("an entry is not an address or range") from error


def check(raw: object, reserved: set[int]) -> dict[str, object]:
    """The request as the installer gets it, or Refused."""

    fields = {"job", "protocols", "wg_port", "hop"}
    if not isinstance(raw, dict) or not (
        fields <= set(raw) <= fields | {"tls_pq", "bbr", "cdn_name"}
        or set(raw) in ({"job", "dns"}, {"job", "admin_allow"}, {"job", "admin_email"})
    ):
        raise Refused("the request has the wrong fields")
    job = raw["job"]
    if not isinstance(job, str) or not JOB.fullmatch(job):
        raise Refused("the job id is malformed")
    if "dns" in raw:
        return check_dns(raw)
    if "admin_allow" in raw:
        return {"job": job, "admin_allow": allow_list(raw["admin_allow"])}
    if "admin_email" in raw:
        email = raw["admin_email"]
        if not isinstance(email, str) or len(email) > 254 or not EMAIL.fullmatch(email):
            raise Refused("the email address is malformed")
        return {"job": job, "admin_email": email}
    tls_pq = raw.get("tls_pq")
    if tls_pq is not None and tls_pq not in TLS_PQ:
        raise Refused("the TLS key exchange setting is not auto, on or off")
    bbr = raw.get("bbr")
    if bbr is not None and bbr not in BBR:
        raise Refused("the BBR setting is not on or off")
    cdn_name = raw.get("cdn_name")
    if cdn_name is not None and not (
        isinstance(cdn_name, str) and len(cdn_name) <= 253 and NAME.fullmatch(cdn_name)
    ):
        raise Refused("the CDN name is not a domain name")
    protocols, hop = raw["protocols"], raw["hop"]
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
    if bbr is not None:
        checked["bbr"] = bbr
    if cdn_name is not None:
        checked["cdn_name"] = cdn_name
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
    if "bbr" in request:
        env["NEBULA_BBR"] = str(request["bbr"])
    if "cdn_name" in request:
        env["NEBULA_CDN_NAME"] = str(request["cdn_name"])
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

    log = re.sub(r"\x1b\[[0-9;]*m", "", log)  # it writes the word in red
    lines = [line for line in log.splitlines() if line.startswith("error: ")]
    reason = (
        lines[-1][len("error: ") :]
        if lines
        else "the installer stopped; see /var/log/nebula-configure.log"
    )
    return re.sub(r"[^\x20-\x7e]", "", reason)[:300]


def set_upstreams(dns_env: Path, upstreams: list[str]) -> None:
    """NEBULA_DNS_UPSTREAMS in dns.env, the rest of it kept (the installer
    keeps it too when run again)."""

    line = "NEBULA_DNS_UPSTREAMS=" + " ".join(f"-u {u}" for u in upstreams)
    kept = [
        old
        for old in dns_env.read_text(encoding="utf-8").splitlines()
        if not old.startswith("NEBULA_DNS_UPSTREAMS=")
    ]
    temporary = dns_env.with_name(f".dns.env.{os.getpid()}.tmp")
    temporary.write_text("\n".join([line, *kept]) + "\n", encoding="utf-8")
    os.chmod(temporary, 0o644)
    os.replace(temporary, dns_env)


def restart_resolver() -> str:
    """systemctl's complaint, or "" once it restarted."""

    done = subprocess.run(
        ["/usr/bin/systemctl", "restart", "nebula-dns"],
        capture_output=True, text=True, timeout=60, check=False,
    )  # fmt: skip
    return "" if done.returncode == 0 else done.stderr or "the restart failed"


def resolver_answers(tries: int = 6, wait: float = 2.0) -> bool:
    """A real query through the resolver: up is not enough, the upstreams
    must answer (a server in Iran with DNS over HTTPS only starts fine and
    answers nothing)."""

    query = bytes.fromhex("abcd01000001000000000000076578616d706c6503636f6d0000010001")
    for _ in range(tries):
        time.sleep(wait)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
            udp.settimeout(3)
            try:
                udp.sendto(query, ("127.0.0.1", 5354))
                reply = udp.recv(512)
            except OSError:
                continue
        # An answer to this query (same id) that is not an error (rcode 0).
        if len(reply) > 12 and reply[:2] == query[:2] and reply[3] & 0x0F == 0:
            return True
    return False


def apply_dns(request: dict[str, object], dns_env: Path = DNS_ENV) -> tuple[int, str]:
    """The upstreams written and the resolver restarted: (exit code, output).
    If it does not answer with them, the old ones are put back."""

    if not dns_env.is_file():
        return 1, "error: this server has no resolver of its own\n"
    old = dns_env.read_text(encoding="utf-8")
    try:
        set_upstreams(dns_env, request["dns"])  # type: ignore[arg-type]
        complaint = restart_resolver()
        if not complaint and resolver_answers():
            return 0, f"upstreams: {' '.join(request['dns'])}\n"  # type: ignore[arg-type]
    except (OSError, subprocess.SubprocessError) as error:
        complaint = str(error)
    dns_env.write_text(old, encoding="utf-8")
    try:
        restart_resolver()
    except (OSError, subprocess.SubprocessError) as error:
        complaint += f"\n{error}"
    return 1, (
        f"{complaint}\nerror: the resolver did not answer with them; the old ones are back\n"
    )


def allow_snippet(allow: str) -> str:
    lines = [f"# From NEBULA_ADMIN_ALLOW={allow} (admin panel)."]
    if allow != "any":
        lines += [f"allow {n};" for n in allow.split(",")] + ["deny all;"]
    return "\n".join(lines) + "\n"


def run(*args: str) -> str:
    """The command's complaint, or "" when it worked."""

    done = subprocess.run(  # noqa: S603 - fixed commands from this file
        list(args), capture_output=True, text=True, timeout=60, check=False
    )
    return "" if done.returncode == 0 else (done.stderr or f"{args[0]} failed")


def apply_allow(
    request: dict[str, object],
    snippet: Path = ALLOW_SNIPPET,
    install_conf: Path = INSTALL_CONF,
) -> tuple[int, str]:
    """The list written for nginx and kept for the installer; nginx checked
    and reloaded, or the old files back."""

    if not snippet.is_file():
        return 1, "error: this server has no admin panel\n"
    allow = str(request["admin_allow"])
    old_snippet = snippet.read_text(encoding="utf-8")
    old_conf = install_conf.read_text(encoding="utf-8") if install_conf.is_file() else None
    try:
        snippet.write_text(allow_snippet(allow), encoding="utf-8")
        complaint = run("/usr/sbin/nginx", "-t") or run("/usr/bin/systemctl", "reload", "nginx")
        if not complaint:
            save_answer(install_conf, "NEBULA_ADMIN_ALLOW", allow)
            return 0, f"admin allow: {allow}\n"
    except (OSError, subprocess.SubprocessError) as error:
        complaint = str(error)
    snippet.write_text(old_snippet, encoding="utf-8")
    if old_conf is not None:
        install_conf.write_text(old_conf, encoding="utf-8")
    try:
        run("/usr/bin/systemctl", "reload", "nginx")
    except (OSError, subprocess.SubprocessError) as error:
        complaint += f"\n{error}"
    return 1, f"{complaint}\nerror: nginx did not take the list; the old one is back\n"


def save_answer(install_conf: Path, name: str, value: str) -> None:
    """The installer's saved answer, so a rerun keeps it (%q of these
    characters is themselves)."""

    old = install_conf.read_text(encoding="utf-8") if install_conf.is_file() else ""
    kept = [line for line in old.splitlines() if not line.startswith(f"{name}=")]
    install_conf.write_text("\n".join([*kept, f"{name}={value}"]) + "\n", encoding="utf-8")
    os.chmod(install_conf, 0o600)


def apply_email(
    request: dict[str, object],
    install_conf: Path = INSTALL_CONF,
    accounts: Path = LETSENCRYPT_ACCOUNTS,
) -> tuple[int, str]:
    """certbot's account told the new address, and the installer's answer."""

    email = str(request["admin_email"])
    try:
        if accounts.is_dir() and any(accounts.iterdir()):
            complaint = run(
                "/usr/bin/certbot", "update_account", f"--email={email}",
                "--no-eff-email", "--non-interactive", "-q",
            )  # fmt: skip
            if complaint:
                return 1, f"{complaint}\nerror: certbot did not take the address\n"
        save_answer(install_conf, "NEBULA_ADMIN_EMAIL", email)
    except (OSError, subprocess.SubprocessError) as error:
        return 1, f"{error}\nerror: the address was not saved\n"
    return 0, f"admin email: {email}\n"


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
        if {"dns", "admin_allow", "admin_email"} & set(request):
            returncode, output = (
                apply_dns(request)
                if "dns" in request
                else apply_allow(request)
                if "admin_allow" in request
                else apply_email(request)
            )
            log.write(output)
            body: dict[str, object] = {
                "job": job, "started_at": started, "finished_at": int(time.time()),
                "enabled": [], "disabled": [],
            }  # fmt: skip
            body |= (
                {"state": "done"}
                if returncode == 0
                else {"state": "failed", "reason": last_error(output)}
            )
            write_result(body)
            return returncode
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
    body = {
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
