"""Import every model so SQLAlchemy and Alembic see the complete schema."""

from nebula_api.models.approval import (
    AccountRequest,
    AccountRequestEvent,
    PasswordResetToken,
    UserActivation,
)
from nebula_api.models.deployment import Deployment
from nebula_api.models.enrollment import NodeEnrollmentToken
from nebula_api.models.identity import (
    AdminMfaRecoveryCode,
    AdminPasskey,
    AdminTotpCredential,
    AdminUser,
    Device,
    RefreshToken,
    User,
    UserSession,
)
from nebula_api.models.operations import (
    AgentOperation,
    AuditChainCheckpoint,
    AuditLog,
    EmailDelivery,
    MailSettings,
    ReconciliationRecord,
    ServerHealth,
    Setting,
)
from nebula_api.models.provisioning import (
    DeviceProtocolCredential,
    WireGuardPeer,
    XrayClient,
)
from nebula_api.models.topology import (
    DeploymentChoice,
    DnsTunnel,
    Protocol,
    ProtocolProfile,
    ProtocolProfilePlatform,
    RelayRoute,
    ServerProtocolCapability,
    UserProtocolPermission,
    UserServerAssignment,
    VPNServer,
)
from nebula_api.models.usage import CredentialUsage, ServerDailyTraffic

__all__ = [
    "AccountRequest",
    "AccountRequestEvent",
    "AdminMfaRecoveryCode",
    "AdminPasskey",
    "AdminTotpCredential",
    "AdminUser",
    "AgentOperation",
    "AuditChainCheckpoint",
    "AuditLog",
    "CredentialUsage",
    "Deployment",
    "DeploymentChoice",
    "Device",
    "DeviceProtocolCredential",
    "DnsTunnel",
    "EmailDelivery",
    "MailSettings",
    "NodeEnrollmentToken",
    "PasswordResetToken",
    "Protocol",
    "ProtocolProfile",
    "ProtocolProfilePlatform",
    "ReconciliationRecord",
    "RefreshToken",
    "RelayRoute",
    "ServerDailyTraffic",
    "ServerHealth",
    "ServerProtocolCapability",
    "Setting",
    "User",
    "UserActivation",
    "UserProtocolPermission",
    "UserServerAssignment",
    "UserSession",
    "VPNServer",
    "WireGuardPeer",
    "XrayClient",
]
