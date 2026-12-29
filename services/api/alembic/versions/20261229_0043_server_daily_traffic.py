"""Each server's traffic per day, and the setting that turns it on.

Revision ID: 20261229_0043
Revises: 20261228_0042
Create Date: 2026-12-29
"""

import sqlalchemy as sa

from alembic import op

revision = "20261229_0043"
down_revision = "20261228_0042"
branch_labels = None
depends_on = None

_INTEGER = (
    "'default_device_limit', 'default_assignment_ttl_days', 'account_request_retention_days', "
    "'audit_retention_days', 'auth_log_retention_days', 'email_retention_days'"
)
_BOOLEAN = "'account_requests_enabled', 'new_server_dns_tunnel'"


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
    op.create_table(
        "server_daily_traffic",
        sa.Column("id", sa.UUID(), nullable=False),
        sa.Column("day", sa.Date(), nullable=False),
        sa.Column("server_id", sa.UUID(), nullable=False),
        sa.Column("received_bytes", sa.BigInteger(), nullable=False),
        sa.Column("sent_bytes", sa.BigInteger(), nullable=False),
        sa.Column(
            "created_at", sa.DateTime(timezone=True), server_default=sa.func.now(), nullable=False
        ),
        sa.Column(
            "updated_at", sa.DateTime(timezone=True), server_default=sa.func.now(), nullable=False
        ),
        sa.CheckConstraint(
            "received_bytes >= 0 AND sent_bytes >= 0",
            name=op.f("ck_server_daily_traffic_totals_are_not_negative"),
        ),
        sa.ForeignKeyConstraint(
            ["server_id"],
            ["vpn_servers.id"],
            name=op.f("fk_server_daily_traffic_server_id_vpn_servers"),
            ondelete="CASCADE",
        ),
        sa.PrimaryKeyConstraint("id", name=op.f("pk_server_daily_traffic")),
        sa.UniqueConstraint("day", "server_id", name="one_row_per_day_and_server"),
    )
    _constraints(f"{_BOOLEAN}, 'daily_traffic_enabled'")


def downgrade() -> None:
    op.execute("DELETE FROM settings WHERE key = 'daily_traffic_enabled'")
    _constraints(_BOOLEAN)
    op.drop_table("server_daily_traffic")
