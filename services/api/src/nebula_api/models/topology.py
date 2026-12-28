"""Protocol registry, server topology, and authorization-independent grants."""

from datetime import datetime
from typing import ClassVar
from uuid import UUID

from sqlalchemy import (
    Boolean,
    CheckConstraint,
    DateTime,
    ForeignKey,
    Index,
    Integer,
    String,
    UniqueConstraint,
    text,
)
from sqlalchemy.dialects.postgresql import CIDR, INET, JSONB
from sqlalchemy.dialects.postgresql import UUID as PostgreSQLUUID
from sqlalchemy.orm import Mapped, mapped_column

from nebula_api.db.base import Base, TimestampMixin, UUIDPrimaryKeyMixin
from nebula_api.models.types import (
    CapabilityState,
    DevicePlatform,
    LifecycleState,
    ProfileState,
    ProtocolEngine,
    ServerState,
    values,
)


def _sql_vocabulary(items: tuple[str, ...]) -> str:
    """Render a trusted closed vocabulary for a SQL CHECK expression."""

    return ", ".join(f"'{item}'" for item in items)


PROTOCOL_CODES = ("wireguard", "vless", "vmess", "trojan", "shadowsocks", "hysteria2")
TRANSPORT_CODES = ("raw", "xhttp", "mkcp", "grpc", "websocket", "httpupgrade", "hysteria")
TRANSPORT_SECURITY_CODES = ("tls", "reality")
FLOW_CODES = ("xtls_vision",)


class Protocol(UUIDPrimaryKeyMixin, TimestampMixin, Base):
    """Reviewed user-facing protocol, never an arbitrary runtime primitive."""

    __tablename__ = "protocols"
    __table_args__ = (
        CheckConstraint(
            f"code IN ({_sql_vocabulary(PROTOCOL_CODES)})",
            name="code_vocabulary",
        ),
        CheckConstraint(
            f"engine IN ({_sql_vocabulary(values(ProtocolEngine))})",
            name="engine_vocabulary",
        ),
        CheckConstraint(
            "(code = 'wireguard' AND engine = 'native_wireguard') OR "
            "(code = 'hysteria2' AND engine = 'hysteria') OR "
            "(code NOT IN ('wireguard', 'hysteria2') AND engine = 'xray')",
            name="code_engine_pair",
        ),
        CheckConstraint("length(display_name) BETWEEN 1 AND 64", name="display_name_length"),
        UniqueConstraint("code", name="uq_protocols_code"),
    )

    code: Mapped[str] = mapped_column(String(32), nullable=False)
    display_name: Mapped[str] = mapped_column(String(64), nullable=False)
    engine: Mapped[str] = mapped_column(String(32), nullable=False)
    is_user_selectable: Mapped[bool] = mapped_column(
        Boolean, nullable=False, default=True, server_default="true"
    )

    def __repr__(self) -> str:
        return f"Protocol(id={self.id!r}, code={self.code!r}, engine={self.engine!r})"


class ProtocolProfile(UUIDPrimaryKeyMixin, TimestampMixin, Base):
    """Versioned, reviewed protocol tuple referencing a trusted template key."""

    __tablename__ = "protocol_profiles"
    __table_args__ = (
        CheckConstraint(
            f"state IN ({_sql_vocabulary(values(ProfileState))})",
            name="state_vocabulary",
        ),
        CheckConstraint(
            f"transport IS NULL OR transport IN ({_sql_vocabulary(TRANSPORT_CODES)})",
            name="transport_vocabulary",
        ),
        CheckConstraint(
            "transport_security IS NULL OR "
            f"transport_security IN ({_sql_vocabulary(TRANSPORT_SECURITY_CODES)})",
            name="transport_security_vocabulary",
        ),
        CheckConstraint(
            f"flow IS NULL OR flow IN ({_sql_vocabulary(FLOW_CODES)})",
            name="flow_vocabulary",
        ),
        CheckConstraint("length(code) BETWEEN 1 AND 64", name="code_length"),
        CheckConstraint("version >= 1", name="version_positive"),
        CheckConstraint("length(display_name) BETWEEN 1 AND 96", name="display_name_length"),
        CheckConstraint("country IS NULL OR country ~ '^[A-Z]{2}$'", name="country_format"),
        CheckConstraint(
            "template_key IS NULL OR template_key ~ '^[a-z0-9][a-z0-9_.-]{0,95}$'",
            name="template_key_format",
        ),
        CheckConstraint(
            "template_version IS NULL OR length(template_version) BETWEEN 1 AND 32",
            name="template_version_length",
        ),
        CheckConstraint(
            "required_port IS NULL OR required_port BETWEEN 1 AND 65535",
            name="required_port_range",
        ),
        CheckConstraint(
            "agent_profile_code IS NULL OR agent_profile_code ~ '^[a-z0-9][a-z0-9-]{0,63}$'",
            name="agent_profile_code_format",
        ),
        UniqueConstraint(
            "code",
            "version",
            name="uq_protocol_profiles_code_version",
        ),
        UniqueConstraint(
            "protocol_id",
            "transport",
            "transport_security",
            "flow",
            "template_key",
            "template_version",
            name="uq_protocol_profiles_reviewed_tuple",
            postgresql_nulls_not_distinct=True,
        ),
    )

    protocol_id: Mapped[UUID] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("protocols.id", ondelete="RESTRICT"),
        nullable=False,
    )
    code: Mapped[str] = mapped_column(String(64), nullable=False)
    version: Mapped[int] = mapped_column(Integer, nullable=False)
    display_name: Mapped[str] = mapped_column(String(96), nullable=False)
    state: Mapped[str] = mapped_column(
        String(24),
        nullable=False,
        default=ProfileState.DRAFT.value,
        server_default=ProfileState.DRAFT.value,
    )
    transport: Mapped[str | None] = mapped_column(String(24))
    transport_security: Mapped[str | None] = mapped_column(String(16))
    flow: Mapped[str | None] = mapped_column(String(24))
    template_key: Mapped[str | None] = mapped_column(String(96))
    template_version: Mapped[str | None] = mapped_column(String(32))
    required_port: Mapped[int | None] = mapped_column(Integer)
    requires_udp: Mapped[bool] = mapped_column(
        Boolean, nullable=False, default=False, server_default="false"
    )
    is_full_tunnel: Mapped[bool] = mapped_column(
        Boolean, nullable=False, default=True, server_default="true"
    )
    # Whether picking this profile should apply ad/tracker/malware-blocking
    # DNS instead of the deployment's normal resolver -- a manually-selected
    # sibling profile (e.g. "vless-xhttp-tls-adblock"), not a per-device
    # toggle, so it shows up in the same picker as every other profile.
    ad_block: Mapped[bool] = mapped_column(
        Boolean, nullable=False, default=False, server_default="false"
    )
    # Set only on an ad_block sibling profile: the REAL profile code this
    # agent inbound is actually configured under (e.g. "vless-xhttp-tls").
    # The ad_block sibling's own `code` (e.g. "vless-xhttp-tls-adblock")
    # exists purely for user-facing selection and DB bookkeeping -- the
    # agent has no concept of ad-block variants, so provisioning must always
    # send it this real code, never the sibling's own. NULL for every
    # non-ad_block profile (including WireGuard, which has no per-profile
    # agent inbound to redirect at all).
    agent_profile_code: Mapped[str | None] = mapped_column(String(64))

    def __repr__(self) -> str:
        return (
            "ProtocolProfile("
            f"id={self.id!r}, code={self.code!r}, version={self.version!r}, "
            f"state={self.state!r})"
        )


class ProtocolProfilePlatform(UUIDPrimaryKeyMixin, TimestampMixin, Base):
    """Client-platform compatibility declared for one reviewed profile."""

    __tablename__ = "protocol_profile_platforms"
    __table_args__ = (
        CheckConstraint(
            f"platform IN ({_sql_vocabulary(values(DevicePlatform))})",
            name="platform_vocabulary",
        ),
        CheckConstraint(
            "minimum_client_version IS NULL OR length(minimum_client_version) BETWEEN 1 AND 32",
            name="minimum_client_version_length",
        ),
        UniqueConstraint(
            "protocol_profile_id",
            "platform",
            name="uq_protocol_profile_platforms_profile_platform",
        ),
    )

    protocol_profile_id: Mapped[UUID] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("protocol_profiles.id", ondelete="RESTRICT"),
        nullable=False,
    )
    platform: Mapped[str] = mapped_column(String(16), nullable=False)
    minimum_client_version: Mapped[str | None] = mapped_column(String(32))
    is_enabled: Mapped[bool] = mapped_column(
        Boolean, nullable=False, default=False, server_default="false"
    )

    def __repr__(self) -> str:
        return (
            "ProtocolProfilePlatform("
            f"id={self.id!r}, profile_id={self.protocol_profile_id!r}, "
            f"platform={self.platform!r})"
        )


class UserProtocolPermission(UUIDPrimaryKeyMixin, TimestampMixin, Base):
    """Profile-level grant; profile access never defaults to allowed."""

    __tablename__ = "user_protocol_permissions"
    __table_args__ = (
        CheckConstraint(
            f"state IN ({_sql_vocabulary(values(CapabilityState))})",
            name="state_vocabulary",
        ),
        CheckConstraint(
            "expires_at IS NULL OR expires_at > granted_at",
            name="expiry_after_grant",
        ),
        CheckConstraint(
            "revoked_at IS NULL OR revoked_at >= granted_at",
            name="revocation_after_grant",
        ),
        CheckConstraint(
            "(state = 'enabled' AND revoked_at IS NULL) OR (state = 'disabled')",
            name="enabled_not_revoked",
        ),
        UniqueConstraint(
            "user_id",
            "protocol_profile_id",
            name="uq_user_protocol_permissions_user_profile",
        ),
    )

    user_id: Mapped[UUID] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("users.id", ondelete="RESTRICT"),
        nullable=False,
    )
    protocol_profile_id: Mapped[UUID] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("protocol_profiles.id", ondelete="RESTRICT"),
        nullable=False,
    )
    granted_by_admin_id: Mapped[UUID | None] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("admin_users.id", ondelete="RESTRICT"),
    )
    state: Mapped[str] = mapped_column(
        String(16),
        nullable=False,
        default=CapabilityState.DISABLED.value,
        server_default=CapabilityState.DISABLED.value,
    )
    granted_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), nullable=False)
    expires_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    revoked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))

    def __repr__(self) -> str:
        return (
            "UserProtocolPermission("
            f"id={self.id!r}, user_id={self.user_id!r}, "
            f"profile_id={self.protocol_profile_id!r}, state={self.state!r})"
        )


class VPNServer(UUIDPrimaryKeyMixin, TimestampMixin, Base):
    """VPN host metadata; secret keys and agent credentials never belong here."""

    __tablename__ = "vpn_servers"
    __table_args__ = (
        CheckConstraint(
            f"state IN ({_sql_vocabulary(values(ServerState))})",
            name="state_vocabulary",
        ),
        CheckConstraint("length(code) BETWEEN 1 AND 64", name="code_length"),
        CheckConstraint("length(display_name) BETWEEN 1 AND 96", name="display_name_length"),
        CheckConstraint("agent_port BETWEEN 1 AND 65535", name="agent_port_range"),
        CheckConstraint(
            "length(agent_host) BETWEEN 1 AND 253 AND agent_host !~ '[/:@[:space:]]'",
            name="agent_host_format",
        ),
        CheckConstraint(
            "length(public_host) BETWEEN 1 AND 253 AND public_host !~ '[/:@[:space:]]'",
            name="public_host_format",
        ),
        CheckConstraint(
            "cdn_host IS NULL OR (cdn_host ~ '^[a-z0-9.-]+$' AND length(cdn_host) <= 253)",
            name="cdn_host_format",
        ),
        CheckConstraint(
            "maximum_devices BETWEEN 1 AND 100000",
            name="maximum_devices_range",
        ),
        CheckConstraint(
            "wireguard_gateway_address IS NULL OR "
            "(wireguard_client_pool IS NOT NULL AND "
            "wireguard_gateway_address <<= wireguard_client_pool AND "
            "masklen(wireguard_gateway_address) IN (32, 128))",
            name="gateway_in_pool",
        ),
        UniqueConstraint("code", name="uq_vpn_servers_code"),
        UniqueConstraint("cdn_host", name="uq_vpn_servers_cdn_host"),
        UniqueConstraint(
            "agent_host",
            "agent_port",
            name="uq_vpn_servers_agent_endpoint",
        ),
    )

    code: Mapped[str] = mapped_column(String(64), nullable=False)
    display_name: Mapped[str] = mapped_column(String(96), nullable=False)
    # ISO 3166 alpha-2, what the apps show a flag by; None when not known.
    country: Mapped[str | None] = mapped_column(String(2))
    state: Mapped[str] = mapped_column(
        String(16),
        nullable=False,
        default=ServerState.DISABLED.value,
        server_default=ServerState.DISABLED.value,
    )
    agent_host: Mapped[str] = mapped_column(String(253), nullable=False)
    agent_port: Mapped[int] = mapped_column(Integer, nullable=False, default=9443)
    public_host: Mapped[str] = mapped_column(String(253), nullable=False)
    # A joined server's own name at Cloudflare, its backup route
    # (server_cdn.py); handed to apps only once it answered through there.
    cdn_host: Mapped[str | None] = mapped_column(String(253))
    cdn_ready: Mapped[bool] = mapped_column(
        Boolean, nullable=False, default=False, server_default=text("false")
    )
    wireguard_client_pool: Mapped[str | None] = mapped_column(CIDR)
    wireguard_gateway_address: Mapped[str | None] = mapped_column(INET)
    maximum_devices: Mapped[int] = mapped_column(
        Integer, nullable=False, default=1000, server_default="1000"
    )

    def __repr__(self) -> str:
        return f"VPNServer(id={self.id!r}, code={self.code!r}, state={self.state!r})"


class ServerProtocolCapability(UUIDPrimaryKeyMixin, TimestampMixin, Base):
    """Explicit enablement of one implemented profile on one VPN server.

    The referenced profile state is a cross-table service invariant. Callers must
    require ``IMPLEMENTABLE_PROFILE_STATE`` before enabling this capability.
    """

    IMPLEMENTABLE_PROFILE_STATE: ClassVar[str] = ProfileState.IMPLEMENTED.value

    __tablename__ = "server_protocol_capabilities"
    __table_args__ = (
        CheckConstraint(
            f"state IN ({_sql_vocabulary(values(CapabilityState))})",
            name="state_vocabulary",
        ),
        CheckConstraint(
            "capacity_limit IS NULL OR capacity_limit BETWEEN 1 AND 100000",
            name="capacity_limit_range",
        ),
        CheckConstraint(
            "validated_profile_version IS NULL OR "
            "length(validated_profile_version) BETWEEN 1 AND 32",
            name="validated_version_length",
        ),
        UniqueConstraint(
            "vpn_server_id",
            "protocol_profile_id",
            name="uq_server_protocol_capabilities_server_profile",
        ),
    )

    vpn_server_id: Mapped[UUID] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("vpn_servers.id", ondelete="RESTRICT"),
        nullable=False,
    )
    protocol_profile_id: Mapped[UUID] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("protocol_profiles.id", ondelete="RESTRICT"),
        nullable=False,
    )
    state: Mapped[str] = mapped_column(
        String(16),
        nullable=False,
        default=CapabilityState.DISABLED.value,
        server_default=CapabilityState.DISABLED.value,
    )
    validated_profile_version: Mapped[str | None] = mapped_column(String(32))
    capacity_limit: Mapped[int | None] = mapped_column(Integer)
    # What the server's agent last told a client of this profile to dial
    # (address, port, SNI, public keys; no client's own secret), and when.
    # A subscription link reuses it for credentials that are already active
    # instead of applying each of them again.
    client_endpoint: Mapped[dict[str, object] | None] = mapped_column(JSONB)
    client_endpoint_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))

    def __repr__(self) -> str:
        return (
            "ServerProtocolCapability("
            f"id={self.id!r}, server_id={self.vpn_server_id!r}, "
            f"profile_id={self.protocol_profile_id!r}, state={self.state!r})"
        )


class UserServerAssignment(UUIDPrimaryKeyMixin, TimestampMixin, Base):
    """Temporal placement of a user on a VPN server."""

    __tablename__ = "user_server_assignments"
    __table_args__ = (
        CheckConstraint(
            f"state IN ({_sql_vocabulary(values(LifecycleState))})",
            name="state_vocabulary",
        ),
        CheckConstraint(
            "expires_at IS NULL OR expires_at > assigned_at",
            name="expiry_after_assignment",
        ),
        CheckConstraint(
            "revoked_at IS NULL OR revoked_at >= assigned_at",
            name="revocation_after_assignment",
        ),
        CheckConstraint(
            "(state = 'active' AND revoked_at IS NULL) OR "
            "(state = 'revoked' AND revoked_at IS NOT NULL)",
            name="state_revocation_pair",
        ),
        Index(
            "uq_user_server_assignments_active_user_server",
            "user_id",
            "vpn_server_id",
            unique=True,
            postgresql_where=text("state = 'active'"),
        ),
        Index("ix_user_server_assignments_server_state", "vpn_server_id", "state"),
    )

    user_id: Mapped[UUID] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("users.id", ondelete="RESTRICT"),
        nullable=False,
    )
    vpn_server_id: Mapped[UUID] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("vpn_servers.id", ondelete="RESTRICT"),
        nullable=False,
    )
    assigned_by_admin_id: Mapped[UUID | None] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("admin_users.id", ondelete="RESTRICT"),
    )
    state: Mapped[str] = mapped_column(
        String(16),
        nullable=False,
        default=LifecycleState.ACTIVE.value,
        server_default=LifecycleState.ACTIVE.value,
    )
    assigned_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), nullable=False)
    expires_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    revoked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))

    def __repr__(self) -> str:
        return (
            "UserServerAssignment("
            f"id={self.id!r}, user_id={self.user_id!r}, "
            f"server_id={self.vpn_server_id!r}, state={self.state!r})"
        )


class RelayRoute(UUIDPrimaryKeyMixin, TimestampMixin, Base):
    """A relay added in the admin panel: a joined server (via) forwarding some
    of its ports to another (exit). Listed to the app beside the relays in
    NEBULA_RELAYS; see nebula_api/relays.py and docs/runbooks/relay.md."""

    __tablename__ = "relay_routes"
    __table_args__ = (
        CheckConstraint("length(code) BETWEEN 1 AND 64", name="code_length"),
        CheckConstraint("length(display_name) BETWEEN 1 AND 96", name="display_name_length"),
        CheckConstraint(
            "length(host) BETWEEN 1 AND 253 AND host !~ '[/@[:space:]]'",
            name="host_format",
        ),
        CheckConstraint("exit_server_id <> via_server_id", name="exit_is_not_via"),
        UniqueConstraint("code", name="uq_relay_routes_code"),
    )

    code: Mapped[str] = mapped_column(String(64), nullable=False)
    display_name: Mapped[str] = mapped_column(String(96), nullable=False)
    exit_server_id: Mapped[UUID] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("vpn_servers.id", ondelete="CASCADE"),
        nullable=False,
    )
    via_server_id: Mapped[UUID] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("vpn_servers.id", ondelete="CASCADE"),
        nullable=False,
    )
    # The relay's address the app dials.
    host: Mapped[str] = mapped_column(String(253), nullable=False)
    # The relay's port for each of the exit's profiles (codes without
    # "-adblock"), in the order the app lists them.
    ports: Mapped[dict[str, int]] = mapped_column(JSONB, nullable=False)
    # Whether it carries REALITY. Off unless an administrator turns it on: a
    # REALITY port answers anyone, and a stranger's connection is passed on
    # to the decoy site, so through a relay every stranger costs the relay
    # server traffic (relays.REALITY_PROFILES).
    reality: Mapped[bool] = mapped_column(
        Boolean, nullable=False, default=False, server_default="false"
    )


class DnsTunnel(UUIDPrimaryKeyMixin, TimestampMixin, Base):
    """A server's DNS tunnel (docs/runbooks/dns-tunnel.md): the names delegated
    to it and the tunnel's key. The key is handed to every signed-in app (it
    reaches only the server's VLESS Encryption inbound, which still wants a
    credential), so it is kept here, apart from the server's own secrets."""

    __tablename__ = "dns_tunnels"
    __table_args__ = (
        CheckConstraint(
            "(engine IN ('cottendns', 'stormdns') AND key ~ '^[0-9a-f]{32}$') OR "
            "(engine = 'soar' AND key ~ '^[A-Za-z0-9+/]{43}=$')",
            name="key_format",
        ),
        CheckConstraint("engine IN ('cottendns', 'stormdns', 'soar')", name="engine_known"),
        UniqueConstraint("vpn_server_id", "engine", name="uq_dns_tunnels_vpn_server_id_engine"),
    )

    vpn_server_id: Mapped[UUID] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("vpn_servers.id", ondelete="CASCADE"),
        nullable=False,
    )
    # Tried in turn by the app: a second name on another domain is a backup.
    domains: Mapped[list[str]] = mapped_column(JSONB, nullable=False)
    # CottenDNS and StormDNS: 32 hex digits, shared with apps. Soar: the
    # server's Ed25519 seed (base64); apps get only its public key.
    key: Mapped[str] = mapped_column(String(44), nullable=False)
    engine: Mapped[str] = mapped_column(String(16), nullable=False, server_default="cottendns")


class DeploymentChoice(UUIDPrimaryKeyMixin, TimestampMixin, Base):
    """A choice an administrator makes for the whole deployment, by name:
    "subscription_host" is the address subscription links name ("auto", or a
    host[:port] from the options the panel offers); the CDN routes
    (nebula_api.cdn_choices) override their compose.env values."""

    __tablename__ = "deployment_choices"
    __table_args__ = (
        CheckConstraint(
            "key IN ('subscription_host', 'cdn_hosts', 'other_cdn_hosts', 'cdn_ech', "
            "'cdn_servers', 'route_order', 'alert_email', 'alert_traffic_gb_per_day')",
            name="key_allowlist",
        ),
        CheckConstraint(
            "(key = 'subscription_host' AND value ~ '^[A-Za-z0-9.:-]+$' "
            "AND char_length(value) <= 260) OR "
            "(key IN ('cdn_hosts', 'other_cdn_hosts') "
            "AND value ~ '^[a-z0-9.,-]*$' AND char_length(value) <= 2000) OR "
            "(key = 'cdn_ech' AND value ~ '^[A-Za-z0-9+/=._:-]*$' "
            "AND char_length(value) <= 4000) OR "
            "(key = 'cdn_servers' AND value ~ '^[A-Za-z0-9_,-]*$' "
            "AND char_length(value) <= 2000) OR "
            "(key = 'route_order' AND value IN ('direct', 'cdn')) OR "
            "(key = 'alert_email' AND value ~ '^(off|[^@[:space:],;<>]+@[^@[:space:],;<>]+)$' "
            "AND char_length(value) <= 320) OR "
            "(key = 'alert_traffic_gb_per_day' AND value ~ '^[0-9]{1,7}$')",
            name="value_format",
        ),
        UniqueConstraint("key", name="uq_deployment_choices_key"),
    )

    key: Mapped[str] = mapped_column(String(64), nullable=False)
    value: Mapped[str] = mapped_column(String(4000), nullable=False)
    updated_by_admin_id: Mapped[UUID | None] = mapped_column(
        PostgreSQLUUID(as_uuid=True),
        ForeignKey("admin_users.id", ondelete="SET NULL"),
    )
