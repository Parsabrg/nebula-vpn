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
from nebula_api.dns_records import UNKNOWN_ADDRESS, Record, ServerAddress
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
