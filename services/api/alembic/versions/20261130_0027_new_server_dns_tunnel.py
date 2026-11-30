"""A setting: whether a new server gets a DNS tunnel of its own.

Revision ID: 20261130_0027
Revises: 20261124_0026
Create Date: 2026-11-30
"""

from alembic import op

revision = "20261130_0027"
down_revision = "20261124_0026"
branch_labels = None
depends_on = None

_INTEGER = (
    "'default_device_limit', 'default_assignment_ttl_days', 'account_request_retention_days', "
    "'audit_retention_days', 'auth_log_retention_days', 'email_retention_days'"
)


def _constraints(boolean: str) -> None:
    op.drop_constraint(op.f("ck_settings_key_allowlist"), "settings", type_="check")
    op.drop_constraint(op.f("ck_settings_key_value_type_pair"), "settings", type_="check")
    op.create_check_constraint(
        op.f("ck_settings_key_allowlist"), "settings", f"key IN ({_INTEGER}, {boolean})"
    )
    op.create_check_constraint(
        op.f("ck_settings_key_value_type_pair"),
        "settings",
        f"(key IN ({_INTEGER}) AND value_type = 'integer') OR "
        f"(key IN ({boolean}) AND value_type = 'boolean')",
    )


def upgrade() -> None:
    _constraints("'account_requests_enabled', 'new_server_dns_tunnel'")


def downgrade() -> None:
    op.execute("DELETE FROM settings WHERE key = 'new_server_dns_tunnel'")
    _constraints("'account_requests_enabled'")
