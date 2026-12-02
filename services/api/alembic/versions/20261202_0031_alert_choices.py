"""Alerts chosen in the panel: where they go, and the daily traffic limit.

Revision ID: 20261202_0031
Revises: 20261202_0030
Create Date: 2026-12-02
"""

from alembic import op

revision = "20261202_0031"
down_revision = "20261202_0030"
branch_labels = None
depends_on = None

_TABLE = "deployment_choices"
_OLD_KEYS = (
    "key IN ('subscription_host', 'cdn_hosts', 'other_cdn_hosts', 'front_hosts', "
    "'cdn_ech', 'cdn_servers')"
)
_OLD_FORMAT = (
    "(key = 'subscription_host' AND value ~ '^[A-Za-z0-9.:-]+$' AND char_length(value) <= 260) OR "
    "(key IN ('cdn_hosts', 'other_cdn_hosts', 'front_hosts') "
    "AND value ~ '^[a-z0-9.,-]*$' AND char_length(value) <= 2000) OR "
    "(key = 'cdn_ech' AND value ~ '^[A-Za-z0-9+/=._:-]*$' AND char_length(value) <= 4000) OR "
    "(key = 'cdn_servers' AND value ~ '^[A-Za-z0-9_,-]*$' AND char_length(value) <= 2000)"
)
_KEYS = _OLD_KEYS.removesuffix(")") + ", 'alert_email', 'alert_traffic_gb_per_day')"
_FORMAT = (
    _OLD_FORMAT + " OR "
    "(key = 'alert_email' AND value ~ '^(off|[^@[:space:],;<>]+@[^@[:space:],;<>]+)$' "
    "AND char_length(value) <= 320) OR "
    "(key = 'alert_traffic_gb_per_day' AND value ~ '^[0-9]{1,7}$')"
)


def _constraints(keys: str, value_format: str) -> None:
    for name in ("key_allowlist", "value_format"):
        op.drop_constraint(op.f(f"ck_{_TABLE}_{name}"), _TABLE, type_="check")
    op.create_check_constraint(op.f(f"ck_{_TABLE}_key_allowlist"), _TABLE, keys)
    op.create_check_constraint(op.f(f"ck_{_TABLE}_value_format"), _TABLE, value_format)


def upgrade() -> None:
    _constraints(_KEYS, _FORMAT)


def downgrade() -> None:
    op.execute(
        "DELETE FROM deployment_choices WHERE key IN ('alert_email', 'alert_traffic_gb_per_day')"
    )
    _constraints(_OLD_KEYS, _OLD_FORMAT)
