"""The DNS tunnels this server should serve, from the control plane:
CottenDNS at the top level, StormDNS and Soar in `engines`, and the router on
port 53 that sends each name to its engine.

Desired state, not an operation: the same request twice changes nothing, so
it needs no idempotency ledger. No names means "no tunnel here". The control
plane sends it when an administrator changes it and again at every reconcile
sweep, so a rebuilt server or a missed push catches up by itself.
"""

from typing import Annotated, Literal

from fastapi import APIRouter, Depends, HTTPException, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field

from nebula_agent.api._dispatch import enforce_body_size_limit
from nebula_agent.drivers.cottendns import apply_cottendns
from nebula_agent.drivers.dns_engines import apply_router, apply_soar, apply_stormdns
from nebula_agent.settings import Settings

router = APIRouter(prefix="/v1/dns-tunnel", tags=["dns-tunnel"])

_NAME = r"^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$"


_Names = Annotated[list[Annotated[str, Field(max_length=253, pattern=_NAME)]], Field(max_length=4)]


class EngineTunnel(BaseModel):
    model_config = ConfigDict(extra="forbid")

    engine: Literal["stormdns", "soar"]
    domains: _Names
    # StormDNS: AES-256-GCM's 32 characters. Soar: the Ed25519 seed, base64.
    key: str = Field(pattern=r"^[0-9a-f]{32}$|^[A-Za-z0-9+/]{43}=$")


class SetDnsTunnelRequest(BaseModel):
    domains: _Names = Field(default_factory=list)
    # AES-256-GCM's 32 characters; CottenDNS reads it as text.
    key: str = Field(default="", pattern=r"^$|^[0-9a-f]{32}$")
    engines: list[EngineTunnel] = Field(default_factory=list, max_length=2)


def _settings(request: Request) -> Settings:
    settings: Settings = request.app.state.settings
    return settings


@router.post(
    "",
    status_code=status.HTTP_204_NO_CONTENT,
    dependencies=[Depends(enforce_body_size_limit)],
)
async def set_dns_tunnel(
    payload: SetDnsTunnelRequest, settings: Annotated[Settings, Depends(_settings)]
) -> Response:
    if payload.domains and not payload.key:
        raise HTTPException(422, "a tunnel needs its key")
    others = {tunnel.engine: tunnel for tunnel in payload.engines}
    if len(others) != len(payload.engines):
        raise HTTPException(422, "one tunnel per engine")
    soar = others.get("soar")
    storm = others.get("stormdns")
    if (soar and "=" not in soar.key) or (storm and "=" in storm.key):
        raise HTTPException(422, "the key does not fit its engine")
    if (payload.domains or others) and not settings.xray_vlessenc_enabled:
        # They forward only to the VLESS Encryption inbound.
        raise HTTPException(status.HTTP_409_CONFLICT, "VLESS Encryption is off on this server")
    await apply_cottendns(settings, payload.domains, payload.key)
    await apply_stormdns(settings, storm.domains if storm else [], storm.key if storm else "")
    await apply_soar(settings, soar.domains if soar else [], soar.key if soar else "")
    await apply_router(
        settings,
        {
            "cottendns": payload.domains,
            "stormdns": storm.domains if storm else [],
            "soar": soar.domains if soar else [],
        },
    )
    return Response(status_code=status.HTTP_204_NO_CONTENT)
