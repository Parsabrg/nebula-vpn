"""This server's protocols and ports, and changing them from the admin panel.

The agent runs unprivileged and cannot open ports or edit /etc, so a change
is a request file for root: nebula-configure.path sees it, and
infrastructure/configure/apply-request.py checks it again and runs
`install.sh --configure` with it, as an administrator would over SSH. Its
result.json says how that went; the control plane reads it here, acts on the
profiles turned on and off, and acknowledges it (POST /v1/protocols/ack).
POST /v1/protocols/state reads it all. A joined server's resolver upstreams
(POST /v1/protocols/dns) go the same way: root writes them to dns.env. So
does the first server's admin allowlist (POST /v1/protocols/admin-allow):
root writes nginx's snippet and reloads it. And the admin email (POST
/v1/protocols/admin-email): root tells certbot and keeps the answer.

The installer restarts this agent on the way, so the settings below are the
new ones once a change is done. XHTTP's port is shown, not changed here: the
installer writes nginx's site for it again on every run.
"""

import ipaddress
import json
import os
import re
import time
import uuid
from pathlib import Path
from typing import Annotated, Literal

from fastapi import APIRouter, Depends, HTTPException, Request, status
from pydantic import BaseModel, Field

from nebula_agent.api._dispatch import enforce_body_size_limit
from nebula_agent.api.v1_usage import listening_ports
from nebula_agent.settings import Settings

router = APIRouter(prefix="/v1/protocols", tags=["protocols"])

Name = Literal["grpc", "ws", "tcp", "hysteria", "ss2022", "vlessenc", "vmess", "reality"]
NAMES: tuple[Name, ...] = (
    "grpc",
    "ws",
    "tcp",
    "hysteria",
    "ss2022",
    "vlessenc",
    "vmess",
    "reality",
)
# VMess and REALITY take their port and the next one.
_WIDTH = {"vmess": 2, "reality": 2}
_UDP_ONLY = {"hysteria"}
_BOTH = {"ss2022"}
# Never a protocol's port: moving a protocol off one later removes its
# firewall rule. The root wrapper adds SSH's own ports.
_RESERVED = frozenset({22, 53, 80, 8444, 8446, 9443})
# nebula-configure.service's TimeoutStartSec, and a margin: a run still
# "running" after this was killed (or the server restarted under it).
_STALE_SECONDS = 1800 + 300
_JOB = re.compile(r"[0-9a-f]{32}")
# A dnsproxy upstream by address; kept in step with the root wrapper's.
_UPSTREAM = re.compile(
    r"(?:(https|h3|tls|quic|tcp|udp)://)?"
    r"([0-9.]+|\[[0-9a-fA-F:.]+\])(?::([0-9]{1,5}))?(/[A-Za-z0-9._~/-]*)?"
)
MAX_UPSTREAMS = 8
MAX_NETWORKS = 32
# Kept in step with the root wrapper's.
_EMAIL = re.compile(
    r"[A-Za-z0-9_][A-Za-z0-9._%+-]{0,63}@[A-Za-z0-9-]{1,63}(?:\.[A-Za-z0-9-]{1,63})+"
)
# A name of at least two labels, lower case. Kept in step likewise.
_NAME = r"^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$"
_ALLOW_LINE = re.compile(r"# From NEBULA_ADMIN_ALLOW=(\S+) ")
# What install.sh wrote for NEBULA_TLS_PQ (post-quantum key exchange in
# nginx); readable by anyone, unlike the installer's own state file.
TLS_GROUPS_FILE = Path("/etc/nginx/conf.d/nebula-tls-groups.conf")
TlsPq = Literal["auto", "on", "off"]
# The same for NEBULA_BBR, and what the kernel uses now.
BBR_FILE = Path("/etc/sysctl.d/98-nebula-bbr.conf")
CONGESTION_FILE = Path("/proc/sys/net/ipv4/tcp_congestion_control")
Bbr = Literal["on", "off"]


class ProtocolState(BaseModel):
    name: Name
    enabled: bool
    port: int


class JobState(BaseModel):
    job: str | None
    state: Literal["pending", "running", "done", "failed"]
    reason: str | None = None
    enabled: list[str] = []
    disabled: list[str] = []


class ProtocolsResponse(BaseModel):
    protocols: list[ProtocolState]
    xhttp_port: int
    wg_port: int
    hop: str
    job: JobState | None
    # The resolver's upstreams; None where it is not this server's own.
    dns_upstreams: list[str] | None = None
    # Who may open the admin panel ("any", or networks); None where there
    # is no panel (a joined server).
    admin_allow: str | None = None
    # The setting, None on a server set up before it; and whether nginx
    # offers X25519MLKEM768 now (auto is off where OpenSSL is older than 3.5).
    tls_pq: TlsPq | None = None
    tls_pq_active: bool = False
    # NEBULA_BBR, None on a server set up before it; and whether the kernel
    # uses BBR now (one without it, or a container, cannot).
    bbr: Bbr | None = None
    bbr_active: bool = False
    # This agent and installer know `cdn_name` below.
    takes_cdn_name: bool = True


class EmailRequest(BaseModel):
    email: str = Field(min_length=3, max_length=254)


class AllowRequest(BaseModel):
    allow: str = Field(min_length=1, max_length=2000)


class DnsRequest(BaseModel):
    upstreams: list[str] = Field(min_length=1, max_length=MAX_UPSTREAMS)


class ProtocolsRequest(BaseModel):
    # The protocols to have on, each with its port; the rest go off.
    protocols: dict[Name, int]
    wg_port: int = Field(ge=1, le=65_535)
    # Hysteria2's port hopping range, "" for none.
    hop: str = Field(pattern=r"^(|[0-9]{4,5}-[0-9]{4,5})$")
    # None: left as it is.
    tls_pq: TlsPq | None = None
    bbr: Bbr | None = None
    # A joined server's own name at a CDN, for its certificate and nginx.
    cdn_name: str | None = Field(default=None, max_length=253, pattern=_NAME)


class Accepted(BaseModel):
    job: str


class Ack(BaseModel):
    job: str = Field(pattern=r"^[0-9a-f]{32}$")


def _settings(request: Request) -> Settings:
    settings: Settings = request.app.state.settings
    return settings


def _folder(settings: Settings) -> Path:
    return Path(str(settings.configure_dir))


def current(settings: Settings) -> dict[str, tuple[bool, int]]:
    return {
        name: (
            bool(getattr(settings, f"xray_{name}_enabled")),
            int(getattr(settings, f"xray_{name}_port")),
        )
        for name in NAMES
    }


def own_ports(settings: Settings) -> tuple[set[int], set[int]]:
    """TCP and UDP ports this server's protocols listen on now."""

    tcp, udp = {settings.xray_public_port}, {settings.wg_listen_port}
    for name, (enabled, port) in current(settings).items():
        if not enabled:
            continue
        ports = {port + i for i in range(_WIDTH.get(name, 1))}
        if name not in _UDP_ONLY:
            tcp |= ports
        if name in _UDP_ONLY or name in _BOTH:
            udp |= ports
    return tcp, udp


def problem(
    payload: ProtocolsRequest,
    settings: Settings,
    busy_tcp: set[int],
    busy_udp: set[int],
) -> str | None:
    """Why the change cannot be made, or None."""

    tcp: list[int] = [settings.xray_public_port]
    udp: list[int] = [payload.wg_port]
    for name, port in payload.protocols.items():
        if not 1 <= port <= 65_535 - _WIDTH.get(name, 1) + 1:
            return f"{name}: {port} is not a port it can use"
        ports = [port + i for i in range(_WIDTH.get(name, 1))]
        if name not in _UDP_ONLY:
            tcp.extend(ports)
        if name in _UDP_ONLY or name in _BOTH:
            udp.extend(ports)
    if len(tcp) != len(set(tcp)) or len(udp) != len(set(udp)):
        return "two protocols on one port"
    taken = (set(tcp) | set(udp)) & _RESERVED
    if taken:
        return f"port {min(taken)} is kept for the server itself"
    if 443 in tcp[1:]:
        return "TCP 443 is nginx's"
    if payload.hop:
        low, high = (int(p) for p in payload.hop.split("-"))
        if not 1024 <= low < high <= 65_535:
            return "the hop range is not low-high within 1024-65535"
        inside = [p for p in udp if low <= p <= high]
        if inside:
            return f"UDP port {inside[0]} is inside the hop range"
    own_tcp, own_udp = own_ports(settings)
    for port in sorted(set(tcp) & busy_tcp - own_tcp):
        return f"TCP port {port} is in use on this server"
    for port in sorted(set(udp) & busy_udp - own_udp):
        return f"UDP port {port} is in use on this server"
    return None


def upstream_problem(upstream: str) -> str | None:
    """Why this is not a dnsproxy upstream by address, or None."""

    match = _UPSTREAM.fullmatch(upstream)
    if match is None:
        return "an upstream is not scheme://address[:port][/path]"
    scheme, address, port, path = match.groups()
    try:
        ipaddress.ip_address(address.strip("[]"))
    except ValueError:
        return f"{address} is not an IP address"
    if address.startswith("[") != (":" in address):
        return "an IPv6 address goes in brackets"
    if port is not None and not 1 <= int(port) <= 65_535:
        return f"{port} is not a port"
    if (path is not None) != (scheme in ("https", "h3")):
        return "a path goes with https:// and h3:// only, and they need one"
    return None


def upstreams(dns_env: Path) -> list[str] | None:
    """The upstreams in dns.env, or None without one."""

    try:
        lines = dns_env.read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        return None
    except OSError:
        # There but unreadable: still this server's own; root can write it.
        return []
    for line in lines:
        if line.startswith("NEBULA_DNS_UPSTREAMS="):
            words = line.partition("=")[2].split()
            return [w for w in words if w != "-u"]
    return []


def allow_list(value: str) -> str | None:
    """ "any", or the networks normalised and comma separated; None when it
    is neither. Root checks it again."""

    if value == "any":
        return value
    parts = [p.strip() for p in value.split(",") if p.strip()]
    if not 1 <= len(parts) <= MAX_NETWORKS:
        return None
    try:
        return ",".join(str(ipaddress.ip_network(p, strict=False)) for p in parts)
    except ValueError:
        return None


def admin_allow(snippet: Path) -> str | None:
    """The list in nginx's snippet; None without one."""

    try:
        first = snippet.read_text(encoding="utf-8").partition("\n")[0]
    except FileNotFoundError:
        return None
    except OSError:
        return "any"
    match = _ALLOW_LINE.match(first + " ")
    return match[1] if match else "any"


def tls_key_exchange(path: Path | None = None) -> tuple[TlsPq | None, bool]:
    """The NEBULA_TLS_PQ setting and whether the hybrid group is in use."""

    try:
        text = (path or TLS_GROUPS_FILE).read_text(encoding="utf-8")
    except OSError:
        return None, False
    setting = re.search(r"NEBULA_TLS_PQ=(auto|on|off)\b", text)
    active = any(
        line.strip().startswith("ssl_ecdh_curve") and "X25519MLKEM768" in line
        for line in text.splitlines()
    )
    return (setting[1] if setting else None), active  # type: ignore[return-value]


def congestion_control(
    path: Path | None = None, kernel: Path | None = None
) -> tuple[Bbr | None, bool]:
    """The NEBULA_BBR setting and whether the kernel uses BBR."""

    try:
        setting = re.search(r"NEBULA_BBR=(on|off)\b", (path or BBR_FILE).read_text("utf-8"))
        active = (kernel or CONGESTION_FILE).read_text("utf-8").strip() == "bbr"
    except OSError:
        return None, False
    return (setting[1] if setting else None), active  # type: ignore[return-value]


def read_job(folder: Path, now: float) -> JobState | None:
    request = folder / "request.json"
    if request.is_file():
        try:
            job = json.loads(request.read_text(encoding="utf-8")).get("job")
        except (OSError, ValueError, AttributeError):
            job = None
        return JobState(job=job if isinstance(job, str) else None, state="pending")
    try:
        raw = json.loads((folder / "result.json").read_text(encoding="utf-8"))
        state = JobState(
            job=raw.get("job"),
            state=raw["state"],
            reason=raw.get("reason"),
            enabled=raw.get("enabled", []),
            disabled=raw.get("disabled", []),
        )
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return None
    started = raw.get("started_at")
    if state.state == "running" and (
        not isinstance(started, int) or now - started > _STALE_SECONDS
    ):
        return state.model_copy(update={"state": "failed", "reason": "the change did not finish"})
    return state


# A POST like the rest of this API (the control plane's client only posts).
@router.post("/state", response_model=ProtocolsResponse)
def protocols(settings: Annotated[Settings, Depends(_settings)]) -> ProtocolsResponse:
    tls_pq, tls_pq_active = tls_key_exchange()
    bbr, bbr_active = congestion_control()
    return ProtocolsResponse(
        protocols=[
            ProtocolState(name=name, enabled=enabled, port=port)
            for name, (enabled, port) in current(settings).items()
        ],
        xhttp_port=settings.xray_public_port,
        wg_port=settings.wg_listen_port,
        hop=settings.xray_hysteria_hop_ports or "",
        job=read_job(_folder(settings), time.time()),
        dns_upstreams=upstreams(Path(str(settings.dns_env_file))),
        admin_allow=admin_allow(Path(str(settings.admin_allow_file))),
        tls_pq=tls_pq,
        tls_pq_active=tls_pq_active,
        bbr=bbr,
        bbr_active=bbr_active,
    )


def _submit(folder: Path, body: dict[str, object]) -> str:
    """The request for root, under a new job id; 409 while one is open."""

    job = read_job(folder, time.time())
    if job is not None and job.state in ("pending", "running"):
        raise HTTPException(status.HTTP_409_CONFLICT, detail="a change is still being made")
    job_id = uuid.uuid4().hex
    folder.mkdir(parents=True, exist_ok=True)
    temporary = folder / f".request.{job_id}.tmp"
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o640)
    with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
        handle.write(json.dumps({"job": job_id, **body}))
    # The path unit fires on the name appearing: whole, never half written.
    os.replace(temporary, folder / "request.json")
    return job_id


@router.post(
    "",
    response_model=Accepted,
    status_code=status.HTTP_202_ACCEPTED,
    dependencies=[Depends(enforce_body_size_limit)],
)
def change(
    payload: ProtocolsRequest, settings: Annotated[Settings, Depends(_settings)]
) -> Accepted:
    folder = _folder(settings)
    job = read_job(folder, time.time())
    if job is not None and job.state in ("pending", "running"):
        raise HTTPException(status.HTTP_409_CONFLICT, detail="a change is still being made")
    reason = problem(
        payload,
        settings,
        set(listening_ports(kind="tcp")),
        set(listening_ports(kind="udp")),
    )
    if reason is not None:
        raise HTTPException(status.HTTP_422_UNPROCESSABLE_CONTENT, detail=reason)
    body: dict[str, object] = {
        "protocols": dict(payload.protocols),
        "wg_port": payload.wg_port,
        "hop": payload.hop,
    }
    if payload.tls_pq is not None:
        body["tls_pq"] = payload.tls_pq
    if payload.bbr is not None:
        body["bbr"] = payload.bbr
    if payload.cdn_name is not None:
        body["cdn_name"] = payload.cdn_name
    return Accepted(job=_submit(folder, body))


@router.post(
    "/dns",
    response_model=Accepted,
    status_code=status.HTTP_202_ACCEPTED,
    dependencies=[Depends(enforce_body_size_limit)],
)
def change_dns(payload: DnsRequest, settings: Annotated[Settings, Depends(_settings)]) -> Accepted:
    """A joined server's resolver upstreams, by address."""

    if upstreams(Path(str(settings.dns_env_file))) is None:
        raise HTTPException(
            status.HTTP_409_CONFLICT, detail="this server has no resolver of its own"
        )
    for upstream in payload.upstreams:
        reason = upstream_problem(upstream)
        if reason is not None:
            raise HTTPException(status.HTTP_422_UNPROCESSABLE_CONTENT, detail=reason)
    if len(set(payload.upstreams)) != len(payload.upstreams):
        raise HTTPException(
            status.HTTP_422_UNPROCESSABLE_CONTENT, detail="an upstream is listed twice"
        )
    return Accepted(job=_submit(_folder(settings), {"dns": list(payload.upstreams)}))


@router.post(
    "/admin-allow",
    response_model=Accepted,
    status_code=status.HTTP_202_ACCEPTED,
    dependencies=[Depends(enforce_body_size_limit)],
)
def change_admin_allow(
    payload: AllowRequest, settings: Annotated[Settings, Depends(_settings)]
) -> Accepted:
    """Who may open the admin panel and admin API (the control plane checks
    that the admin asking stays in it)."""

    if admin_allow(Path(str(settings.admin_allow_file))) is None:
        raise HTTPException(status.HTTP_409_CONFLICT, detail="this server has no admin panel")
    allow = allow_list(payload.allow)
    if allow is None:
        raise HTTPException(
            status.HTTP_422_UNPROCESSABLE_CONTENT,
            detail=f"any, or 1 to {MAX_NETWORKS} addresses or ranges separated by commas",
        )
    return Accepted(job=_submit(_folder(settings), {"admin_allow": allow}))


@router.post(
    "/admin-email",
    response_model=Accepted,
    status_code=status.HTTP_202_ACCEPTED,
    dependencies=[Depends(enforce_body_size_limit)],
)
def change_admin_email(
    payload: EmailRequest, settings: Annotated[Settings, Depends(_settings)]
) -> Accepted:
    """certbot's contact on this server, and the installer's answer."""

    if not _EMAIL.fullmatch(payload.email):
        raise HTTPException(
            status.HTTP_422_UNPROCESSABLE_CONTENT, detail="the email address is malformed"
        )
    return Accepted(job=_submit(_folder(settings), {"admin_email": payload.email}))


@router.post("/ack", status_code=status.HTTP_204_NO_CONTENT)
def ack(payload: Ack, settings: Annotated[Settings, Depends(_settings)]) -> None:
    """The control plane has acted on a finished change: forget it."""

    folder = _folder(settings)
    job = read_job(folder, time.time())
    if job is not None and job.job == payload.job and job.state in ("done", "failed"):
        # Kept as the last acknowledged result, for an administrator (and the
        # installer test) to read; the state above reads only result.json.
        try:
            (folder / "result.json").replace(folder / "acked.json")
        except FileNotFoundError:
            pass
