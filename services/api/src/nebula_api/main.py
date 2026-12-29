"""FastAPI application factory and process entry point."""

import asyncio
from collections.abc import AsyncIterator, Awaitable, Callable
from contextlib import asynccontextmanager
from functools import partial
from typing import Any, Literal, cast
from uuid import UUID

from fastapi import Depends, FastAPI, Request, Response, status
from pydantic import BaseModel, ConfigDict
from redis.asyncio import Redis

from nebula_api import __version__
from nebula_api.access.routes import router as access_router
from nebula_api.access.service import AccessService
from nebula_api.account.routes import router as account_router
from nebula_api.account.service import AccountService
from nebula_api.accounts.email_outbox import (
    EmailOutboxRedisClient,
    outbox_password_reset_delivery,
)
from nebula_api.accounts.routes import admin_router as account_request_admin_router
from nebula_api.accounts.routes import router as account_request_router
from nebula_api.accounts.service import AccountRequestService
from nebula_api.admin_management import AdminManagementService
from nebula_api.admin_management import router as admin_management_router
from nebula_api.agent_client.client import AgentClient, AgentClientBuilder
from nebula_api.alert_settings import router as alert_admin_router
from nebula_api.api_routes import router as api_routes_router
from nebula_api.audit.routes import router as audit_log_router
from nebula_api.audit.service import AuditLogService
from nebula_api.auth.admin_authorization import require_admin_session
from nebula_api.auth.admin_routes import router as admin_auth_router
from nebula_api.auth.admin_service import AdminAuthService
from nebula_api.auth.http import install_auth_http_safeguards
from nebula_api.auth.key_material import load_auth_key_material
from nebula_api.auth.redis_state import RedisAuthState, RedisClient
from nebula_api.auth.user_routes import router as user_auth_router
from nebula_api.auth.user_service import PasswordResetDelivery, UserAuthService
from nebula_api.backup_settings import router as backup_admin_router
from nebula_api.cdn_choices import load_saved as load_saved_cdn
from nebula_api.cdn_choices import router as cdn_admin_router
from nebula_api.client_release import router as client_release_router
from nebula_api.cloudflare_token import router as cloudflare_token_router
from nebula_api.db.engine import SessionFactory, create_database_engine, create_session_factory
from nebula_api.db.schema import schema_is_current
from nebula_api.deployment_settings import router as deployment_settings_router
from nebula_api.devices.routes import router as devices_router
from nebula_api.dns_profiles import ResolverHealth
from nebula_api.dns_tunnel import router as dns_tunnel_router
from nebula_api.dns_tunnels import list_tunnels
from nebula_api.email_deliveries.routes import router as email_delivery_router
from nebula_api.email_deliveries.service import EmailDeliveryService
from nebula_api.enrollment.routes import admin_router as enrollment_admin_router
from nebula_api.enrollment.routes import router as enrollment_router
from nebula_api.enrollment.service import EnrollmentService
from nebula_api.mail_settings import router as mail_admin_router
from nebula_api.metrics import MetricsMiddleware, configure_logging, exposition
from nebula_api.pairing import PairingService
from nebula_api.pairing import router as pairing_router
from nebula_api.provisioning.reconciliation import ReconciliationSummary, reconcile_now
from nebula_api.provisioning.service import ProvisioningService
from nebula_api.relays import RelayCatalog, RelayHealth, ServerReads
from nebula_api.relays import router as relay_report_router
from nebula_api.request_limits import RequestBodyLimitMiddleware
from nebula_api.security_status import SecurityStatusService
from nebula_api.servers.routes import router as server_discovery_router
from nebula_api.servers.service import ServerDiscoveryService
from nebula_api.settings import Settings, get_settings
from nebula_api.subscription import router as subscription_router
from nebula_api.topology_admin.admin_allow_routes import router as admin_allow_router
from nebula_api.topology_admin.admin_email_routes import router as admin_email_router
from nebula_api.topology_admin.dns_records_routes import router as dns_records_admin_router
from nebula_api.topology_admin.dns_tunnel_routes import router as dns_tunnel_admin_router
from nebula_api.topology_admin.protocols_routes import router as protocols_admin_router
from nebula_api.topology_admin.relays_routes import router as relays_admin_router
from nebula_api.topology_admin.routes import router as topology_admin_router
from nebula_api.topology_admin.service import TopologyAdminService
from nebula_api.topology_admin.subscription_link_routes import (
    router as subscription_link_admin_router,
)
from nebula_api.traffic_overview import router as traffic_overview_router
from nebula_api.usage.counters import CounterKeepingAgentClient
from nebula_api.usage.service import UsageLedger, UsageService
from nebula_api.user_management.routes import router as user_management_router
from nebula_api.user_management.service import UserManagementService

ReadinessCheck = Callable[[], Awaitable[bool]]


class ProbeResponse(BaseModel):
    """Non-sensitive health response shared by orchestration probes."""

    model_config = ConfigDict(extra="forbid", frozen=True)

    status: Literal["ok", "ready", "not_ready"]
    service: Literal["nebula-api"] = "nebula-api"
    version: str = __version__


def create_app(
    settings: Settings | None = None,
    *,
    readiness_check: ReadinessCheck | None = None,
    user_auth_service: UserAuthService | None = None,
    admin_auth_service: AdminAuthService | None = None,
    account_request_service: AccountRequestService | None = None,
    audit_log_service: AuditLogService | None = None,
    email_delivery_service: EmailDeliveryService | None = None,
    topology_admin_service: TopologyAdminService | None = None,
    user_management_service: UserManagementService | None = None,
    provisioning_service: ProvisioningService | None = None,
    server_discovery_service: ServerDiscoveryService | None = None,
    account_service: AccountService | None = None,
    access_service: AccessService | None = None,
    password_reset_delivery: PasswordResetDelivery | None = None,
) -> FastAPI:
    """Create an API instance with startup and database-gated readiness."""

    runtime_settings = settings or get_settings()
    configure_logging(runtime_settings.log_level)
    database_engine = None
    redis_client: Redis | None = None
    effective_user_auth_service = user_auth_service
    effective_admin_auth_service = admin_auth_service
    effective_account_request_service = account_request_service
    effective_audit_log_service = audit_log_service
    effective_email_delivery_service = email_delivery_service
    effective_topology_admin_service = topology_admin_service
    effective_user_management_service = user_management_service
    effective_provisioning_service = provisioning_service
    effective_server_discovery_service = server_discovery_service
    relay_catalog: RelayCatalog | None = None
    dns_tunnel_sessions: SessionFactory | None = None
    dns_tunnel_agents: AgentClientBuilder | None = None
    effective_account_service = account_service
    effective_access_service = access_service
    effective_readiness_check: ReadinessCheck
    # Shared: the account screen reads an allowance and the admin panel
    # grants one, and both must agree about what has been used.
    effective_usage_service: UsageService | None = None
    # Mints and redeems node enrolment tokens.
    effective_enrollment_service: EnrollmentService | None = None
    # Answers a generic app's pairing request and the panel's pairing link.
    pairing_service: PairingService | None = None
    # Owners managing the other admins; built with the admin sign-in.
    admin_management_service: AdminManagementService | None = None

    if readiness_check is None:
        database_engine = create_database_engine(
            runtime_settings.database_url.get_secret_value(),
            connect_timeout_seconds=runtime_settings.database_connect_timeout_seconds,
            statement_timeout_ms=runtime_settings.database_statement_timeout_ms,
        )

        redis_client = Redis.from_url(runtime_settings.redis_url.get_secret_value())

        # Reset codes go out through the outbox the worker sends from, like
        # every other account email. Without a sender none was ever created.
        if password_reset_delivery is None:
            password_reset_delivery = cast(
                PasswordResetDelivery,
                outbox_password_reset_delivery(
                    cast(EmailOutboxRedisClient, redis_client),
                    ttl_minutes=runtime_settings.password_reset_ttl_minutes,
                ),
            )

        # Every change a server is asked for can reset its traffic counters,
        # so the client that makes them records the counters around each one.
        usage_ledger = UsageLedger(
            create_session_factory(database_engine), daily_traffic=runtime_settings.daily_traffic
        )

        def agent_client_builder(agent_host: str, agent_port: int) -> AgentClient:
            return CounterKeepingAgentClient(
                agent_host=agent_host,
                agent_port=agent_port,
                settings=runtime_settings,
                ledger=usage_ledger,
            )

        if effective_user_auth_service is None:
            key_material = load_auth_key_material(runtime_settings)
            redis_auth_state = RedisAuthState(
                cast(RedisClient, redis_client),
                key_ring=key_material.token_peppers,
                current_key_version=runtime_settings.token_key_version,
            )
            effective_user_auth_service = UserAuthService(
                create_session_factory(database_engine),
                redis_auth_state,
                key_material,
                runtime_settings,
            )
            if effective_admin_auth_service is None:
                effective_admin_auth_service = AdminAuthService(
                    create_session_factory(database_engine),
                    redis_auth_state,
                    key_material,
                    runtime_settings,
                )
            admin_management_service = AdminManagementService(
                create_session_factory(database_engine), redis_auth_state
            )
            if effective_account_request_service is None:
                effective_account_request_service = AccountRequestService(
                    create_session_factory(database_engine),
                    redis_auth_state,
                    cast(EmailOutboxRedisClient, redis_client),
                    key_material,
                    runtime_settings,
                )
            if effective_user_management_service is None:
                effective_user_management_service = UserManagementService(
                    create_session_factory(database_engine),
                    redis_auth_state,
                    runtime_settings,
                )
            if effective_access_service is None:
                effective_access_service = AccessService(
                    create_session_factory(database_engine),
                    redis_auth_state,
                    runtime_settings,
                )
            if effective_provisioning_service is None:
                effective_provisioning_service = ProvisioningService(
                    create_session_factory(database_engine),
                    redis_auth_state,
                    runtime_settings,
                    agent_client_builder,
                    key_material,
                )
        if effective_audit_log_service is None:
            effective_audit_log_service = AuditLogService(create_session_factory(database_engine))
        if effective_email_delivery_service is None:
            effective_email_delivery_service = EmailDeliveryService(
                create_session_factory(database_engine)
            )
        if effective_topology_admin_service is None:
            reconciliation_sessions = create_session_factory(database_engine)

            async def reconcile(
                target_id: UUID | None,
            ) -> tuple[ReconciliationSummary, ReconciliationSummary]:
                # Keys read per call, as the CLI does: the Xray pass decrypts
                # client UUIDs, and the key files can be rotated in place.
                return await reconcile_now(
                    reconciliation_sessions,
                    agent_client_builder,
                    runtime_settings,
                    load_auth_key_material(runtime_settings),
                    target_id=target_id,
                )

            effective_topology_admin_service = TopologyAdminService(
                create_session_factory(database_engine),
                agent_client_builder=agent_client_builder,
                reconciler=reconcile,
            )
        if effective_server_discovery_service is None:
            effective_server_discovery_service = ServerDiscoveryService(
                create_session_factory(database_engine)
            )
        relay_catalog = RelayCatalog(create_session_factory(database_engine))
        dns_tunnel_sessions = create_session_factory(database_engine)
        dns_tunnel_agents = agent_client_builder
        effective_usage_service = UsageService(
            create_session_factory(database_engine),
            key_material,
            daily_traffic=runtime_settings.daily_traffic,
        )
        # Built from the same pepper ring every other opaque token uses, so
        # an enrolment token is namespaced against them rather than merely
        # different in shape.
        effective_enrollment_service = EnrollmentService(
            create_session_factory(database_engine),
            key_material.token_peppers,
            runtime_settings.token_key_version,
        )
        pairing_service = PairingService(create_session_factory(database_engine), runtime_settings)
        if effective_account_service is None:
            effective_account_service = AccountService(
                create_session_factory(database_engine),
                effective_usage_service,
            )

        async def database_and_redis_readiness_check() -> bool:
            try:
                database_ready, redis_ready = await asyncio.gather(
                    schema_is_current(database_engine),
                    redis_client.ping(),
                )
            except Exception:
                return False
            return database_ready and bool(redis_ready)

        effective_readiness_check = database_and_redis_readiness_check
    else:
        effective_readiness_check = readiness_check

    @asynccontextmanager
    async def lifespan(app: FastAPI) -> AsyncIterator[None]:
        loading: asyncio.Task[None] | None = None
        if database_engine is not None:
            loading = asyncio.create_task(
                load_saved_cdn(app, runtime_settings, create_session_factory(database_engine))
            )
            # Normally done before the first request; a database not up yet
            # leaves compose.env's values and the task retries meanwhile.
            await asyncio.wait({loading}, timeout=10)
        app.state.ready = True
        try:
            yield
        finally:
            app.state.ready = False
            if loading is not None:
                loading.cancel()
            if database_engine is not None:
                await database_engine.dispose()
            if redis_client is not None:
                await redis_client.aclose()

    application = FastAPI(
        title="Nebula API",
        version=__version__,
        docs_url=None,
        redoc_url=None,
        openapi_url=None,
        lifespan=lifespan,
    )
    application.state.ready = False
    application.state.settings = runtime_settings
    # compose.env's, before the panel's CDN choices go on top (cdn_choices).
    application.state.base_settings = runtime_settings
    application.state.pairing_service = pairing_service
    application.state.database_engine = database_engine
    application.state.redis_client = redis_client
    application.state.user_auth_service = effective_user_auth_service
    application.state.admin_auth_service = effective_admin_auth_service
    application.state.admin_management_service = admin_management_service
    application.state.account_request_service = effective_account_request_service
    application.state.audit_log_service = effective_audit_log_service
    application.state.email_delivery_service = effective_email_delivery_service
    application.state.topology_admin_service = effective_topology_admin_service
    application.state.security_status_service = (
        SecurityStatusService(
            database_engine, redis_client, runtime_settings, effective_topology_admin_service
        )
        if database_engine is not None and effective_topology_admin_service is not None
        else None
    )
    application.state.user_management_service = effective_user_management_service
    application.state.provisioning_service = effective_provisioning_service
    application.state.server_discovery_service = effective_server_discovery_service
    application.state.resolver_health = (
        ResolverHealth(cast(Any, redis_client)) if redis_client is not None else None
    )
    application.state.relay_health = (
        RelayHealth(cast(Any, redis_client)) if redis_client is not None else None
    )
    application.state.server_reads = (
        ServerReads(cast(Any, redis_client)) if redis_client is not None else None
    )
    application.state.relay_catalog = relay_catalog
    # DNS tunnels (dns_tunnels.py): the list apps get, and what the admin
    # routes change and push to the servers' agents.
    application.state.dns_tunnel_sessions = dns_tunnel_sessions
    application.state.dns_tunnel_agents = dns_tunnel_agents
    application.state.dns_tunnel_source = (
        partial(list_tunnels, dns_tunnel_sessions) if dns_tunnel_sessions else None
    )
    application.state.account_service = effective_account_service
    application.state.usage_service = effective_usage_service
    application.state.enrollment_service = effective_enrollment_service
    application.state.access_service = effective_access_service
    application.state.password_reset_delivery = password_reset_delivery
    install_auth_http_safeguards(application, runtime_settings)
    application.add_middleware(
        RequestBodyLimitMiddleware,
        max_bytes=runtime_settings.max_request_bytes,
    )
    # Outermost, so a request refused by a middleware is counted too.
    application.add_middleware(MetricsMiddleware)
    application.include_router(user_auth_router)
    application.include_router(admin_auth_router)
    application.include_router(account_request_router)
    application.include_router(devices_router)
    application.include_router(server_discovery_router)
    application.include_router(api_routes_router)
    application.include_router(dns_tunnel_router)
    application.include_router(pairing_router)
    application.include_router(client_release_router)
    application.include_router(account_router)
    application.include_router(subscription_router)
    application.include_router(relay_report_router)
    application.include_router(enrollment_router)
    # Every admin router needs a signed-in admin before anything else runs,
    # so a new route that forgets its own check is still closed. Handlers
    # keep their calls: those return the principal and check role, CSRF and
    # step-up. The admin auth router and pairing mix public routes in and
    # carry the same dependency per route instead.
    for admin_router in (
        admin_management_router,
        account_request_admin_router,
        audit_log_router,
        email_delivery_router,
        topology_admin_router,
        user_management_router,
        traffic_overview_router,
        access_router,
        dns_tunnel_admin_router,
        protocols_admin_router,
        admin_allow_router,
        admin_email_router,
        dns_records_admin_router,
        deployment_settings_router,
        relays_admin_router,
        subscription_link_admin_router,
        cdn_admin_router,
        mail_admin_router,
        alert_admin_router,
        backup_admin_router,
        cloudflare_token_router,
        enrollment_admin_router,
    ):
        application.include_router(admin_router, dependencies=[Depends(require_admin_session)])

    @application.get("/healthz", response_model=ProbeResponse, tags=["probes"])
    async def health() -> ProbeResponse:
        return ProbeResponse(status="ok", service="nebula-api", version=__version__)

    @application.get("/metrics", include_in_schema=False)
    async def metrics() -> Response:
        body, content_type = exposition()
        return Response(content=body, media_type=content_type)

    @application.get(
        "/readyz",
        response_model=ProbeResponse,
        responses={status.HTTP_503_SERVICE_UNAVAILABLE: {"model": ProbeResponse}},
        tags=["probes"],
    )
    async def readiness(request: Request, response: Response) -> ProbeResponse:
        database_ready = False
        if request.app.state.ready:
            try:
                async with asyncio.timeout(runtime_settings.readiness_timeout_seconds):
                    database_ready = await effective_readiness_check()
            except TimeoutError:
                database_ready = False
        if not request.app.state.ready or not database_ready:
            response.status_code = status.HTTP_503_SERVICE_UNAVAILABLE
            return ProbeResponse(status="not_ready")
        return ProbeResponse(status="ready")

    return application


app = create_app()
