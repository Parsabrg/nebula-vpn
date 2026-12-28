"""mTLS HTTP client for one VPN agent's typed operation API.

A server row identifies one agent (docs/architecture.md: "For one VPS, a
server row identifies the local agent"), so a client is always constructed
per-server from that row's agent_host/agent_port -- never a single global
base URL. `AgentClient.__init__` itself does no I/O; entering the context
manager builds the SSL context from the configured cert/key/CA files
(raising immediately if they don't exist), but the actual TCP connection and
TLS handshake to the agent stay lazy until the first request.
"""

import asyncio
import os
import ssl
from collections.abc import Callable
from types import TracebackType
from typing import Literal, Self

import httpx
from pydantic import BaseModel

from nebula_api.agent_client.models import (
    CollectUsageRequest,
    CollectUsageResponse,
    DisableDeviceRequest,
    DisableDeviceResponse,
    EnableDeviceRequest,
    EnableDeviceResponse,
    HealthRequest,
    HealthResponse,
    ProvisionDeviceRequest,
    ProvisionDeviceResponse,
    ProvisionXrayClientRequest,
    ProvisionXrayClientResponse,
    PruneXrayClientsRequest,
    PruneXrayClientsResponse,
    ReconcileRequest,
    ReconcileResponse,
    ReconcileXrayClientRequest,
    ReconcileXrayClientResponse,
    RevokeDeviceRequest,
    RevokeDeviceResponse,
    RevokeXrayClientRequest,
    RevokeXrayClientResponse,
    SetDnsTunnelRequest,
    SetRelayRequest,
    XrayHealthRequest,
    XrayHealthResponse,
)
from nebula_api.settings import Settings

_GENERIC_DETAIL = "Request was not accepted"


class AgentClientError(Exception):
    """Base class for all agent-client failures."""


class AgentUnreachable(AgentClientError):
    """The request never reached the agent (connection refused, DNS failure,
    connect timeout) -- safe to treat the operation as not applied."""


class AgentResponseAmbiguous(AgentClientError):
    """The request may have reached the agent but the response was lost
    (read timeout, dropped connection) -- the operation's actual outcome is
    unknown and must not be guessed; defer to reconciliation."""


class AgentRejected(AgentClientError):
    """The agent returned a clean 4xx/5xx -- safe to treat as a definite
    outcome, using the agent's own error detail."""

    def __init__(self, status_code: int, detail: str) -> None:
        super().__init__(f"agent rejected the request ({status_code}): {detail}")
        self.status_code = status_code
        self.detail = detail


class AgentResponseInvalid(AgentClientError):
    """The agent returned 2xx but the body failed local model validation."""


# Fields newer than some agents, which reject what they do not know: left
# out unless set, so a request that does not use them reads as it always did.
_SENT_ONLY_WHEN_SET = ("preshared_key", "tls_pq", "bbr", "cdn_name")


def _agent_base_url(agent_host: str, agent_port: int) -> str:
    return f"https://{agent_host}:{agent_port}"


def _build_mtls_context(cert_file: str, key_file: str, ca_file: str) -> ssl.SSLContext:
    """The mTLS context for every call to a VPN agent.

    This used to cap at TLS 1.2. uvicorn's asyncio TLS transport -- the agent's
    server -- dropped the connection with no log output when a 1.3 handshake
    was combined with mandatory client-certificate verification and httpcore's
    multi-write request pattern. The cap was a targeted workaround, and it was
    correct at the time: a raw single-shot send and a 1.2-capped client both
    succeeded where 1.3 failed, against the same agent and certs.

    It is gone because the bug is gone. Re-tested against the production agent
    from inside the API container -- same certificates, same uvicorn, httpx
    0.28.1, OpenSSL 3.0.20 -- with a body large enough to force the multi-write
    pattern the failure needed: five of five requests completed at 1.3, and
    five of five at 1.2. Keeping the cap after that would be a permanent
    downgrade maintained out of habit.

    To re-check after upgrading uvicorn or httpx: POST a >32KB body to a path
    the agent does not serve, with and without a maximum_version, and confirm
    both return 404 rather than hanging. A path that 404s is deliberate -- it
    exercises the whole channel while provisioning nothing.
    """

    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    # Explicit rather than inherited: this channel carries provisioning
    # commands, and the default floor is a property of whichever Python and
    # OpenSSL the image happens to ship.
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_verify_locations(ca_file)
    context.load_cert_chain(cert_file, key_file)
    return context


def _extract_detail(response: httpx.Response) -> str:
    try:
        body = response.json()
    except ValueError:
        return _GENERIC_DETAIL
    if isinstance(body, dict):
        detail = body.get("detail")
        if isinstance(detail, str):
            return detail
    return _GENERIC_DETAIL


# Below the agent's own keep-alive (120 s, nebula_agent.serve), so this
# end always drops an idle connection first and never sends on one the agent
# has just closed.
KEEPALIVE_EXPIRY_SECONDS = 60.0

_shared_clients: dict[tuple[object, ...], httpx.AsyncClient] = {}
_closing: set[asyncio.Task[None]] = set()


def _shared_client(base_url: str, mtls: tuple[str, str, str], timeout: float) -> httpx.AsyncClient:
    """One kept-alive client per agent, so calls reuse a TLS connection.

    Keyed by the certificate files' modification times, so a rotated
    certificate is picked up by the next call, and by the running event loop,
    because a client cannot outlive the loop it was made in (the CLI runs a
    loop per command).
    """

    loop = asyncio.get_running_loop()
    stamps = tuple(os.stat(path).st_mtime_ns for path in mtls)
    key = (id(loop), base_url, mtls, stamps, timeout)
    client = _shared_clients.get(key)
    if client is None or client.is_closed:
        for old in [k for k in _shared_clients if k[1] == base_url and k != key]:
            stale = _shared_clients.pop(old)
            if old[0] == id(loop):
                closing = loop.create_task(stale.aclose())
                _closing.add(closing)
                closing.add_done_callback(_closing.discard)
        cert_file, key_file, ca_file = mtls
        client = httpx.AsyncClient(
            base_url=base_url,
            verify=_build_mtls_context(cert_file, key_file, ca_file),
            timeout=timeout,
            limits=httpx.Limits(
                max_connections=20,
                max_keepalive_connections=4,
                keepalive_expiry=KEEPALIVE_EXPIRY_SECONDS,
            ),
        )
        _shared_clients[key] = client
    return client


class _EmptyRequest(BaseModel):
    """The body of a question that needs no detail."""


class _SecurityRequest(BaseModel):
    traffic_gb_per_day: int | None


class AgentProtocol(BaseModel):
    name: str
    enabled: bool
    port: int


class AgentProtocolJob(BaseModel):
    """A change root is making, or made (state pending/running/done/failed)."""

    job: str | None
    state: str
    reason: str | None = None
    enabled: list[str] = []
    disabled: list[str] = []


class AgentProtocols(BaseModel):
    protocols: list[AgentProtocol]
    xhttp_port: int
    wg_port: int
    hop: str
    job: AgentProtocolJob | None
    # A joined server's resolver upstreams; None on the first server.
    dns_upstreams: list[str] | None = None
    # The first server's admin allowlist; None on a joined server.
    admin_allow: str | None = None
    # NEBULA_TLS_PQ and whether nginx offers X25519MLKEM768; absent from
    # agents older than the setting.
    tls_pq: Literal["auto", "on", "off"] | None = None
    tls_pq_active: bool = False
    # NEBULA_BBR and whether the kernel uses BBR; absent likewise.
    bbr: Literal["on", "off"] | None = None
    bbr_active: bool = False
    # Whether it can be given a CDN name; absent from older agents.
    takes_cdn_name: bool = False


class SetAdminEmailRequest(BaseModel):
    email: str


class SetAdminAllowRequest(BaseModel):
    allow: str


class SetDnsUpstreamsRequest(BaseModel):
    upstreams: list[str]


class SetProtocolsRequest(BaseModel):
    # The protocols to have on, each with its port; the rest go off.
    protocols: dict[str, int]
    wg_port: int
    hop: str
    # None: left as it is.
    tls_pq: Literal["auto", "on", "off"] | None = None
    bbr: Literal["on", "off"] | None = None
    cdn_name: str | None = None


class _ProtocolsAck(BaseModel):
    job: str


class AgentClient:
    """One VPN agent's typed operation API, over mutual TLS."""

    def __init__(
        self,
        *,
        agent_host: str,
        agent_port: int,
        settings: Settings,
        transport: httpx.AsyncBaseTransport | None = None,
    ) -> None:
        """`transport` is a test-only hook (e.g. httpx.MockTransport) that
        bypasses the mTLS cert/key/CA requirement entirely -- production
        callers never pass it."""

        self._mtls: tuple[str, str, str] | None = None
        if transport is None:
            # Existence rather than configuration: these resolve to a default
            # inside the state directory that `nebula-api initialize` fills
            # in, so an unset path is normal and a missing file is the real
            # fault -- and one worth naming here, because the alternative is
            # an SSL error from three layers down that says nothing about
            # which end of the deployment was never initialised.
            material = (
                settings.resolved_agent_client_cert_file,
                settings.resolved_agent_client_key_file,
                settings.resolved_agent_trusted_ca_file,
            )
            absent = [str(path) for path in material if not path.exists()]
            if absent:
                raise AgentClientError(
                    "the control plane has no client certificate for the agent link ("
                    + ", ".join(absent)
                    + " missing); run `nebula-api initialize`"
                )
            self._mtls = (str(material[0]), str(material[1]), str(material[2]))
        self._agent_host = agent_host
        self._agent_port = agent_port
        self._timeout_seconds = settings.agent_request_timeout_seconds
        self._transport = transport
        self._client: httpx.AsyncClient | None = None
        self._owns_client = False

    async def __aenter__(self) -> Self:
        base_url = _agent_base_url(self._agent_host, self._agent_port)
        if self._transport is not None:
            self._client = httpx.AsyncClient(
                base_url=base_url, transport=self._transport, timeout=self._timeout_seconds
            )
            self._owns_client = True
        elif self._mtls is not None:
            self._client = _shared_client(base_url, self._mtls, self._timeout_seconds)
            self._owns_client = False
        else:
            raise AgentClientError("agent mTLS client certificate/key/CA are not configured")
        return self

    async def __aexit__(
        self,
        exc_type: type[BaseException] | None,
        exc_value: BaseException | None,
        traceback: TracebackType | None,
    ) -> None:
        if self._client is not None and self._owns_client:
            await self._client.aclose()
        self._client = None

    async def _post(
        self, path: str, request: BaseModel, exclude: set[str] | None = None
    ) -> httpx.Response:
        if self._client is None:
            raise AgentClientError("AgentClient must be used as an async context manager")
        payload = request.model_dump(mode="json", exclude=exclude)
        for name in _SENT_ONLY_WHEN_SET:
            if name in payload and payload[name] is None:
                del payload[name]
        try:
            return await self._client.post(path, json=payload)
        except (httpx.ConnectError, httpx.ConnectTimeout, httpx.PoolTimeout) as error:
            raise AgentUnreachable(str(error)) from error
        except (
            httpx.ReadTimeout,
            httpx.WriteTimeout,
            httpx.WriteError,
            httpx.RemoteProtocolError,
        ) as error:
            raise AgentResponseAmbiguous(str(error)) from error
        except httpx.RequestError as error:
            # Anything else (local protocol error, decoding error, ...): we
            # cannot be certain the request never reached the agent, so err
            # on the side of ambiguous rather than silently marking failed.
            raise AgentResponseAmbiguous(str(error)) from error

    async def _call[ResponseT: BaseModel](
        self, path: str, request: BaseModel, response_model: type[ResponseT]
    ) -> ResponseT:
        response = await self._post(path, request)
        if response.status_code >= 400:
            raise AgentRejected(response.status_code, _extract_detail(response))
        try:
            return response_model.model_validate(response.json())
        except (ValueError, TypeError) as error:
            raise AgentResponseInvalid(str(error)) from error

    async def provision_device(self, request: ProvisionDeviceRequest) -> ProvisionDeviceResponse:
        return await self._call("/v1/operations/provision-device", request, ProvisionDeviceResponse)

    async def revoke_device(self, request: RevokeDeviceRequest) -> RevokeDeviceResponse:
        return await self._call("/v1/operations/revoke-device", request, RevokeDeviceResponse)

    async def enable_device(self, request: EnableDeviceRequest) -> EnableDeviceResponse:
        return await self._call("/v1/operations/enable-device", request, EnableDeviceResponse)

    async def disable_device(self, request: DisableDeviceRequest) -> DisableDeviceResponse:
        return await self._call("/v1/operations/disable-device", request, DisableDeviceResponse)

    async def health(self, request: HealthRequest) -> HealthResponse:
        return await self._call("/v1/operations/health", request, HealthResponse)

    async def failed_units(self) -> list[str] | None:
        """The server's failed Nebula units; None from an agent too old to say."""

        response = await self._post("/v1/units/failed", _EmptyRequest())
        if response.status_code == 404:
            return None
        if response.status_code >= 400:
            raise AgentRejected(response.status_code, _extract_detail(response))
        try:
            failed = response.json()["failed"]
        except (ValueError, TypeError, KeyError) as error:
            raise AgentResponseInvalid(str(error)) from error
        if not isinstance(failed, list) or not all(isinstance(u, str) for u in failed):
            raise AgentResponseInvalid("failed units are not a list of names")
        return [str(unit) for unit in failed]

    async def security(
        self, traffic_gb_per_day: int | None
    ) -> tuple[str | None, list[tuple[str, str]]] | None:
        """The server's latest security findings (when checked, ISO time, and
        summary/detail pairs), handing it the deployment's traffic limit;
        None from an agent too old to say."""

        response = await self._post(
            "/v1/security", _SecurityRequest(traffic_gb_per_day=traffic_gb_per_day)
        )
        if response.status_code == 404:
            return None
        if response.status_code >= 400:
            raise AgentRejected(response.status_code, _extract_detail(response))
        try:
            body = response.json()
            findings = [(str(f["summary"]), str(f["detail"])) for f in body["findings"]]
            checked = body["checked_at"]
        except (ValueError, TypeError, KeyError) as error:
            raise AgentResponseInvalid(str(error)) from error
        return (str(checked) if checked is not None else None), findings

    async def reconcile(self, request: ReconcileRequest) -> ReconcileResponse:
        return await self._call("/v1/operations/reconcile", request, ReconcileResponse)

    async def protocols(self) -> AgentProtocols | None:
        """The server's protocols, ports and any change in progress; None from
        an agent too old to say."""

        response = await self._post("/v1/protocols/state", _EmptyRequest())
        if response.status_code == 404:
            return None
        if response.status_code >= 400:
            raise AgentRejected(response.status_code, _extract_detail(response))
        try:
            return AgentProtocols.model_validate(response.json())
        except (ValueError, TypeError) as error:
            raise AgentResponseInvalid(str(error)) from error

    async def set_protocols(self, request: SetProtocolsRequest) -> str:
        """Ask root on the server to make this change; the job's id."""

        response = await self._post("/v1/protocols", request)
        if response.status_code >= 400:
            raise AgentRejected(response.status_code, _extract_detail(response))
        try:
            return str(response.json()["job"])
        except (ValueError, TypeError, KeyError) as error:
            raise AgentResponseInvalid(str(error)) from error

    async def set_dns_upstreams(self, request: SetDnsUpstreamsRequest) -> str:
        """Ask root on the server for these resolver upstreams; the job's id."""

        response = await self._post("/v1/protocols/dns", request)
        if response.status_code >= 400:
            raise AgentRejected(response.status_code, _extract_detail(response))
        try:
            return str(response.json()["job"])
        except (ValueError, TypeError, KeyError) as error:
            raise AgentResponseInvalid(str(error)) from error

    async def set_admin_allow(self, request: SetAdminAllowRequest) -> str:
        """Ask root on the first server for this admin allowlist; the job's id."""

        response = await self._post("/v1/protocols/admin-allow", request)
        if response.status_code >= 400:
            raise AgentRejected(response.status_code, _extract_detail(response))
        try:
            return str(response.json()["job"])
        except (ValueError, TypeError, KeyError) as error:
            raise AgentResponseInvalid(str(error)) from error

    async def set_admin_email(self, request: SetAdminEmailRequest) -> str:
        """Ask root on the server to give certbot this address; the job's id."""

        response = await self._post("/v1/protocols/admin-email", request)
        if response.status_code >= 400:
            raise AgentRejected(response.status_code, _extract_detail(response))
        try:
            return str(response.json()["job"])
        except (ValueError, TypeError, KeyError) as error:
            raise AgentResponseInvalid(str(error)) from error

    async def ack_protocols(self, job: str) -> None:
        response = await self._post("/v1/protocols/ack", _ProtocolsAck(job=job))
        if response.status_code >= 400:
            raise AgentRejected(response.status_code, _extract_detail(response))

    async def set_relay(self, request: SetRelayRequest) -> None:
        """Ask the agent's server to be this relay; root applies it there."""

        response = await self._post("/v1/relay", request)
        if response.status_code >= 400:
            raise AgentRejected(response.status_code, _extract_detail(response))

    async def set_dns_tunnel(self, request: SetDnsTunnelRequest) -> None:
        """The DNS tunnel the agent's server should serve (desired state)."""

        # Agents from before StormDNS and Soar refuse a field they do not know.
        response = await self._post(
            "/v1/dns-tunnel", request, exclude=None if request.engines else {"engines"}
        )
        if response.status_code >= 400:
            raise AgentRejected(response.status_code, _extract_detail(response))

    async def collect_usage(self, request: CollectUsageRequest) -> CollectUsageResponse:
        return await self._call("/v1/usage/collect", request, CollectUsageResponse)

    async def provision_xray_client(
        self, request: ProvisionXrayClientRequest
    ) -> ProvisionXrayClientResponse:
        return await self._call(
            "/v1/xray-operations/provision-client", request, ProvisionXrayClientResponse
        )

    async def revoke_xray_client(
        self, request: RevokeXrayClientRequest
    ) -> RevokeXrayClientResponse:
        return await self._call(
            "/v1/xray-operations/revoke-client", request, RevokeXrayClientResponse
        )

    async def reconcile_xray_client(
        self, request: ReconcileXrayClientRequest
    ) -> ReconcileXrayClientResponse:
        return await self._call(
            "/v1/xray-operations/reconcile-client", request, ReconcileXrayClientResponse
        )

    async def prune_xray_clients(
        self, request: PruneXrayClientsRequest
    ) -> PruneXrayClientsResponse:
        return await self._call(
            "/v1/xray-operations/prune-clients", request, PruneXrayClientsResponse
        )

    async def xray_health(self, request: XrayHealthRequest) -> XrayHealthResponse:
        return await self._call("/v1/xray-operations/health", request, XrayHealthResponse)


AgentClientBuilder = Callable[[str, int], AgentClient]
"""Builds an AgentClient from (agent_host, agent_port) -- the injection point
provisioning/service.py uses so tests can supply a fake."""
