"""Making the deployment's DNS records at the DNS provider (Cloudflare).

Optional: an administrator who gives the installer a Cloudflare API token
(NEBULA_CLOUDFLARE_DNS_TOKEN, kept in the secrets folder) lets the control
plane create and correct the records dns_records.py lists, instead of
copying them across by hand. Without one, the list and its live check are
the whole feature.

The token needs Zone:Read and DNS:Edit on the zones the names live in, and
nothing else. It is read from its file each time, so a new one written by
`install.sh --configure` applies without a restart, and is never logged.
"""

from __future__ import annotations

from collections.abc import Iterable
from dataclasses import dataclass
from typing import Any
from uuid import UUID, uuid4

import httpx

from nebula_api.auth.audit import add_audit_event
from nebula_api.db.engine import SessionFactory
from nebula_api.dns_records import UNKNOWN_ADDRESS, Record, ServerAddress, public_ip
from nebula_api.settings import Settings

API = "https://api.cloudflare.com/client/v4"


class ProviderError(Exception):
    """What Cloudflare said went wrong, in its own words."""


@dataclass(frozen=True)
class Applied:
    record: Record
    # "created", "updated", or None when nothing was changed.
    change: str | None
    detail: str


def token(settings: Settings) -> str | None:
    """The Cloudflare API token, or None without one (no file, or empty)."""

    path = settings.cloudflare_dns_token_file
    if path is None:
        return None
    try:
        value = path.read_text(encoding="utf-8").strip()
    except OSError:
        return None
    return value or None


async def zones(secret: str) -> list[str]:
    """The zones a token can see, which every working token may list: how a
    token is tried before the panel saves it. ProviderError with Cloudflare's
    words otherwise."""

    async with httpx.AsyncClient(
        base_url=API, timeout=15, headers={"Authorization": f"Bearer {secret}"}
    ) as client:
        try:
            result = await _call(client, "GET", "/zones", params={"per_page": 50})
        except httpx.HTTPError as error:
            raise ProviderError("Cloudflare could not be reached") from error
    return [str(zone["name"]) for zone in result or []]


async def _call(client: httpx.AsyncClient, method: str, path: str, **kwargs: Any) -> Any:
    response = await client.request(method, path, **kwargs)
    try:
        body = response.json()
    except ValueError:
        body = {}
    if not response.is_success or not body.get("success"):
        errors = body.get("errors") or []
        message = errors[0].get("message") if errors else None
        raise ProviderError(message or f"Cloudflare answered HTTP {response.status_code}")
    return body["result"]


async def _zone(client: httpx.AsyncClient, name: str, zones: dict[str, str | None]) -> str | None:
    """The id of the zone that holds the name: its closest enclosing one
    the token can see."""

    labels = name.split(".")
    for start in range(len(labels) - 1):
        candidate = ".".join(labels[start:])
        if candidate not in zones:
            found = await _call(client, "GET", "/zones", params={"name": candidate})
            zones[candidate] = str(found[0]["id"]) if found else None
        if zones[candidate]:
            return zones[candidate]
    return None


async def _upsert(
    client: httpx.AsyncClient, zone: str, record: Record, *, create_only: bool = False
) -> str | None:
    path = f"/zones/{zone}/dns_records"
    body: dict[str, Any] = {
        "type": record.type,
        "name": record.name,
        "content": record.value,
        "ttl": 1,  # automatic
    }
    if record.type == "A":
        body["proxied"] = record.proxied
    existing = await _call(client, "GET", path, params={"name": record.name, "type": record.type})
    if record.type == "TXT":
        # Added beside what is there, never in place of it: a name may hold
        # several TXT records, and one the administrator wrote is theirs.
        values = {str(r.get("content", "")).strip('"').lower() for r in existing}
        if record.value.lower() in values:
            return None
        await _call(client, "POST", path, json=body)
        return "created"
    if existing:
        if str(existing[0].get("content", "")).lower() == record.value.lower():
            return None
        if create_only:
            raise ProviderError("this name already points somewhere else")
        await _call(client, "PUT", f"{path}/{existing[0]['id']}", json=body)
        return "updated"
    await _call(client, "POST", path, json=body)
    return "created"


async def apply(
    secret: str, records: Iterable[Record], *, create_only: bool = False
) -> list[Applied]:
    """Creates each record, or corrects the one of its name and type, one at
    a time; a failure is reported and the rest still go ahead. create_only
    never changes a record that points elsewhere (a joining server's)."""

    results: list[Applied] = []
    zones: dict[str, str | None] = {}
    async with httpx.AsyncClient(
        base_url=API, timeout=15, headers={"Authorization": f"Bearer {secret}"}
    ) as client:
        for record in records:
            if record.value == UNKNOWN_ADDRESS:
                results.append(Applied(record, None, "this server's address is unknown"))
                continue
            try:
                zone = await _zone(client, record.name, zones)
                if zone is None:
                    results.append(
                        Applied(record, None, "no zone for this name in the Cloudflare account")
                    )
                    continue
                change = await _upsert(client, zone, record, create_only=create_only)
            except (ProviderError, httpx.HTTPError) as error:
                results.append(Applied(record, None, str(error) or type(error).__name__))
                continue
            results.append(Applied(record, change, change or "already in place"))
    return results


async def audit(
    sessions: SessionFactory,
    applied: Iterable[Applied],
    known: Iterable[ServerAddress],
    *,
    admin_id: UUID | None,
) -> None:
    """One audit entry per record changed, against the server it is for: by
    the admin, or by the system (the CLI, the installer) without one."""

    ids = {server.code: server.id for server in known}
    async with sessions() as session:
        for result in applied:
            target = ids.get(result.record.server_code or "")
            if result.change is None or target is None:
                continue
            event: dict[str, Any] = {
                "target_kind": "vpn_server",
                "target_id": target,
                "event_code": "server_changed",
                "outcome": "succeeded",
                "request_id": uuid4(),
                "reason_code": f"dns_record_{result.change}",
            }
            if admin_id is None:
                add_audit_event(session, actor_kind="system", actor_id=None, **event)
            else:
                add_audit_event(session, actor_kind="admin", actor_id=admin_id, **event)
        await session.commit()


# --- The CDN route's settings at Cloudflare --------------------------------
# A proxied name alone does not carry tunnels: Cloudflare takes them on 443
# and must be told the server's port, gRPC needs its own inbound, TLS to the
# server must be checked for that name alone, and the zone must pass
# WebSocket and gRPC at all (infrastructure/nginx/README.md). Each is made
# here, the same way every time, so nothing about the route is hand work.

_ORIGIN = "http_request_origin"
_CONFIG = "http_config_settings"
_ZONE_SETTINGS = ("websockets",)
# Network -> gRPC has no setting in Cloudflare's API ("Undefined zone
# setting: grpc"), so it is the one step left to the dashboard; said once.
_GRPC_BY_HAND = "Network -> gRPC must be On in the dashboard (Cloudflare has no API for it)"


@dataclass(frozen=True)
class CdnApplied:
    name: str
    what: str
    # "created", "updated", or None when nothing was changed.
    change: str | None
    detail: str
    ok: bool = True


def cdn_rules(
    name: str, origin_port: int, grpc_port: int, *, hosts: Iterable[str] = ()
) -> dict[str, list[dict[str, Any]]]:
    """The rules one CDN name needs, by phase, in the order they must run. Given
    [hosts], one set for all of those, described as [name]: a zone holds only
    so many rules. A later Origin Rule wins, so gRPC's comes after the general one. gRPC is
    told apart by its content type, so the rule holds whatever the service
    is called."""

    listed = " ".join(f'"{h}"' for h in sorted(hosts))
    host = f"http.host in {{{listed}}}" if listed else f'http.host eq "{name}"'
    grpc = 'any(http.request.headers["content-type"][*] contains "application/grpc")'
    # The certificate's own check: a zone that sends everything to HTTPS
    # would otherwise bring it to a port whose certificate does not cover
    # the name yet. It goes to port 80 in plain HTTP, where it is answered.
    acme = 'starts_with(http.request.uri.path, "/.well-known/acme-challenge/")'
    return {
        _ORIGIN: [
            {
                "description": f"nebula: {name} to the server's port",
                "expression": f"({host} and ssl and not {acme})",
                "action": "route",
                "action_parameters": {"origin": {"port": origin_port}},
                "enabled": True,
            },
            {
                "description": f"nebula: {name} gRPC to its own inbound",
                "expression": f"({host} and ssl and {grpc})",
                "action": "route",
                "action_parameters": {"origin": {"port": grpc_port}},
                "enabled": True,
            },
        ],
        _CONFIG: [
            {
                "description": f"nebula: {name} checks the server's certificate",
                "expression": f"({host} and not {acme})",
                "action": "set_config",
                "action_parameters": {"ssl": "strict"},
                "enabled": True,
            },
            {
                "description": f"nebula: {name} certificate check over plain HTTP",
                "expression": f"({host} and {acme})",
                "action": "set_config",
                "action_parameters": {"ssl": "flexible"},
                "enabled": True,
            },
        ],
    }


_KEPT = ("id", "ref", "description", "expression", "action", "action_parameters", "enabled")


def merge_rules(
    existing: list[dict[str, Any]], wanted: list[dict[str, Any]]
) -> tuple[list[dict[str, Any]], list[tuple[str, str]]]:
    """The phase's rules with the wanted ones in place, and what changed.

    A rule already doing exactly this (made by hand, say) is left alone; one
    of ours that drifted is replaced where it stands; a missing one is added
    at the end. Every other rule is kept as it is."""

    rules = [{k: rule[k] for k in _KEPT if k in rule} for rule in existing]
    changes: list[tuple[str, str]] = []
    for want in wanted:
        same = next(
            (
                r
                for r in rules
                if r.get("expression") == want["expression"]
                and r.get("action") == want["action"]
                and r.get("action_parameters") == want["action_parameters"]
                and r.get("enabled", True)
            ),
            None,
        )
        if same is not None:
            continue
        ours = next(
            (i for i, r in enumerate(rules) if r.get("description") == want["description"]), None
        )
        if ours is None:
            rules.append(dict(want))
            changes.append((want["description"], "created"))
        else:
            kept: dict[str, Any] = {k: rules[ours][k] for k in ("id", "ref") if k in rules[ours]}
            rules[ours] = {**kept, **want}
            changes.append((want["description"], "updated"))
    return rules, changes


async def _entrypoint(client: httpx.AsyncClient, zone: str, phase: str) -> list[dict[str, Any]]:
    response = await client.get(f"/zones/{zone}/rulesets/phases/{phase}/entrypoint")
    if response.status_code == 404:
        return []
    try:
        body = response.json()
    except ValueError:
        body = {}
    if not response.is_success or not body.get("success"):
        errors = body.get("errors") or []
        message = errors[0].get("message") if errors else None
        raise ProviderError(message or f"Cloudflare answered HTTP {response.status_code}")
    return list(body["result"].get("rules") or [])


async def _cdn_name(
    client: httpx.AsyncClient,
    zone: str,
    name: str,
    origin_port: int,
    grpc_port: int,
    hosts: Iterable[str] = (),
) -> list[CdnApplied]:
    results: list[CdnApplied] = []
    for phase, wanted in cdn_rules(name, origin_port, grpc_port, hosts=hosts).items():
        what = "origin rules" if phase == _ORIGIN else "configuration rule"
        rules, changes = merge_rules(await _entrypoint(client, zone, phase), wanted)
        if changes:
            await _call(
                client,
                "PUT",
                f"/zones/{zone}/rulesets/phases/{phase}/entrypoint",
                json={"rules": rules},
            )
        for description, change in changes:
            results.append(CdnApplied(name, what, change, description.removeprefix("nebula: ")))
        if not changes:
            results.append(CdnApplied(name, what, None, "already in place"))
    return results


async def _zone_settings(client: httpx.AsyncClient, zone: str, name: str) -> list[CdnApplied]:
    results: list[CdnApplied] = []
    for setting in _ZONE_SETTINGS:
        current = await _call(client, "GET", f"/zones/{zone}/settings/{setting}")
        if current.get("value") == "on":
            results.append(CdnApplied(name, setting, None, f"{setting} already on"))
            continue
        await _call(client, "PATCH", f"/zones/{zone}/settings/{setting}", json={"value": "on"})
        results.append(CdnApplied(name, setting, "updated", f"{setting} turned on for the zone"))
    results.append(CdnApplied(name, "grpc", None, _GRPC_BY_HAND))
    return results


async def apply_cdn(
    secret: str, settings: Settings, known: Iterable[ServerAddress] = ()
) -> list[CdnApplied]:
    """Every CDN name's rules and its zone's settings at Cloudflare, the
    joined servers' own names (server_cdn.py) in one shared set of rules. A name
    in no zone the token sees (another CDN's) is skipped and said so; a
    failure is reported and the rest still go ahead."""

    names = [n.strip().lower() for n in settings.cdn_host.split(",") if n.strip()]
    results: list[CdnApplied] = []
    zones: dict[str, str | None] = {}
    done_zones: set[str] = set()
    async with httpx.AsyncClient(
        base_url=API, timeout=15, headers={"Authorization": f"Bearer {secret}"}
    ) as client:
        for name in names:
            try:
                zone = await _zone(client, name, zones)
                if zone is None:
                    results.append(CdnApplied(name, "cdn", None, "not in this Cloudflare account"))
                    continue
                apex = next(z for z, found in zones.items() if found == zone)
                if name.count(".") - apex.count(".") > 1:
                    # Cloudflare's free certificate covers *.<zone> and no
                    # deeper, so apps could never finish TLS with this name.
                    results.append(
                        CdnApplied(
                            name,
                            "cdn",
                            None,
                            f"Cloudflare's free certificate covers only one level under {apex}; "
                            f"use a name like cdn-x.{apex} (install.sh NEBULA_CDN_NAME)",
                            ok=False,
                        )
                    )
                    continue
                results.extend(
                    await _cdn_name(
                        client, zone, name, settings.cdn_origin_port, settings.cdn_grpc_port
                    )
                )
                if zone not in done_zones:
                    done_zones.add(zone)
                    results.extend(await _zone_settings(client, zone, name))
            except (ProviderError, httpx.HTTPError) as error:
                results.append(
                    CdnApplied(name, "cdn", None, str(error) or type(error).__name__, ok=False)
                )
        shared: dict[str, list[str]] = {}
        for name in sorted({s.cdn_host for s in known if s.cdn_host}):
            try:
                if (zone := await _zone(client, name, zones)) is None:
                    raise ProviderError(f"{name} is not in this Cloudflare account")
                shared.setdefault(zone, []).append(name)
            except (ProviderError, httpx.HTTPError) as error:
                results.append(
                    CdnApplied(name, "cdn", None, str(error) or type(error).__name__, ok=False)
                )
        for zone, hosts in shared.items():
            try:
                # The ports every joined server answers the CDN on.
                results.extend(await _cdn_name(client, zone, "joined servers", 8445, 8447, hosts))
                if zone not in done_zones:
                    results.extend(await _zone_settings(client, zone, hosts[0]))
            except (ProviderError, httpx.HTTPError) as error:
                results.append(
                    CdnApplied(hosts[0], "cdn", None, str(error) or type(error).__name__, ok=False)
                )
    return results


async def audit_cdn(
    sessions: SessionFactory,
    applied: Iterable[CdnApplied],
    known: Iterable[ServerAddress],
    *,
    admin_id: UUID | None,
) -> None:
    """One audit entry per CDN setting changed, against the control plane's
    own server: the route leads to it."""

    local = next((s for s in known if not public_ip(s.agent_host) and s.id is not None), None)
    changed = [a for a in applied if a.change is not None]
    if local is None or not changed:
        return
    async with sessions() as session:
        for result in changed:
            event: dict[str, Any] = {
                "target_kind": "vpn_server",
                "target_id": local.id,
                "event_code": "server_changed",
                "outcome": "succeeded",
                "request_id": uuid4(),
                "reason_code": f"cdn_setting_{result.change}",
            }
            if admin_id is None:
                add_audit_event(session, actor_kind="system", actor_id=None, **event)
            else:
                add_audit_event(session, actor_kind="admin", actor_id=admin_id, **event)
        await session.commit()
