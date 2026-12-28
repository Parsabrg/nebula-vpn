"""Which route apps try first, chosen in the panel; web hosts are gone.

A web host in front of the server ("front_hosts") carried XHTTP only and is
no longer offered, so what was saved for it is deleted.

Revision ID: 20261228_0040
Revises: 20261222_0039
Create Date: 2026-12-28
"""

from alembic import op

revision = "20261228_0040"
down_revision = "20261222_0039"
branch_labels = None
depends_on = None

_TABLE = "deployment_choices"


def _keys(cdn: str, more: str) -> str:
    return (
        f"key IN ('subscription_host', {cdn}, 'cdn_ech', 'cdn_servers', {more}"
        "'alert_email', 'alert_traffic_gb_per_day')"
    )


def _format(cdn: str, more: str) -> str:
    return (
        "(key = 'subscription_host' AND value ~ '^[A-Za-z0-9.:-]+$' "
        "AND char_length(value) <= 260) OR "
        f"(key IN ({cdn}) AND value ~ '^[a-z0-9.,-]*$' AND char_length(value) <= 2000) OR "
        "(key = 'cdn_ech' AND value ~ '^[A-Za-z0-9+/=._:-]*$' AND char_length(value) <= 4000) OR "
        "(key = 'cdn_servers' AND value ~ '^[A-Za-z0-9_,-]*$' AND char_length(value) <= 2000) OR "
        f"{more}"
        "(key = 'alert_email' AND value ~ '^(off|[^@[:space:],;<>]+@[^@[:space:],;<>]+)$' "
        "AND char_length(value) <= 320) OR "
        "(key = 'alert_traffic_gb_per_day' AND value ~ '^[0-9]{1,7}$')"
    )


_CDN = "'cdn_hosts', 'other_cdn_hosts'"
_ORDER = "(key = 'route_order' AND value IN ('direct', 'cdn')) OR "


def _constraints(keys: str, value_format: str) -> None:
    for name in ("key_allowlist", "value_format"):
        op.drop_constraint(op.f(f"ck_{_TABLE}_{name}"), _TABLE, type_="check")
    op.create_check_constraint(op.f(f"ck_{_TABLE}_key_allowlist"), _TABLE, keys)
    op.create_check_constraint(op.f(f"ck_{_TABLE}_value_format"), _TABLE, value_format)


def upgrade() -> None:
    # First: the new checks refuse a table that still holds one.
    op.execute("DELETE FROM deployment_choices WHERE key = 'front_hosts'")
    _constraints(_keys(_CDN, "'route_order', "), _format(_CDN, _ORDER))


def downgrade() -> None:
    op.execute("DELETE FROM deployment_choices WHERE key = 'route_order'")
    old = f"{_CDN}, 'front_hosts'"
    _constraints(_keys(old, ""), _format(old, ""))
