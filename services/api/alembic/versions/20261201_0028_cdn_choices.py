"""CDN routes chosen in the panel: CDN names, web-host fronts, ECH, servers.

They came only from compose.env (NEBULA_CDN_HOST, NEBULA_OTHER_CDN_HOSTS, NEBULA_FRONT_HOSTS,
NEBULA_CDN_ECH, NEBULA_CDN_SERVERS); an operator setting up their own CDN or
web host had to edit it on the server. Saved here, they override it.

Revision ID: 20261201_0028
Revises: 20261130_0027
Create Date: 2026-12-01
"""

import sqlalchemy as sa

from alembic import op

revision = "20261201_0028"
down_revision = "20261130_0027"
branch_labels = None
depends_on = None

_TABLE = "deployment_choices"
_OLD_KEYS = "key IN ('subscription_host')"
_OLD_FORMAT = "value ~ '^[A-Za-z0-9.:-]{1,260}$'"
_KEYS = (
    "key IN ('subscription_host', 'cdn_hosts', 'other_cdn_hosts', 'front_hosts', "
    "'cdn_ech', 'cdn_servers')"
)
# Empty is a choice too: "none", overriding whatever compose.env says. The
# lengths are separate: PostgreSQL refuses a repetition count above 255.
_FORMAT = (
    "(key = 'subscription_host' AND value ~ '^[A-Za-z0-9.:-]+$' AND char_length(value) <= 260) OR "
    "(key IN ('cdn_hosts', 'other_cdn_hosts', 'front_hosts') "
    "AND value ~ '^[a-z0-9.,-]*$' AND char_length(value) <= 2000) OR "
    "(key = 'cdn_ech' AND value ~ '^[A-Za-z0-9+/=._:-]*$' AND char_length(value) <= 4000) OR "
    "(key = 'cdn_servers' AND value ~ '^[A-Za-z0-9_,-]*$' AND char_length(value) <= 2000)"
)


def _constraints(keys: str, value_format: str) -> None:
    for name in ("key_allowlist", "value_format"):
        op.drop_constraint(op.f(f"ck_{_TABLE}_{name}"), _TABLE, type_="check")
    op.create_check_constraint(op.f(f"ck_{_TABLE}_key_allowlist"), _TABLE, keys)
    op.create_check_constraint(op.f(f"ck_{_TABLE}_value_format"), _TABLE, value_format)


def upgrade() -> None:
    op.alter_column(_TABLE, "value", type_=sa.String(4000), existing_nullable=False)
    _constraints(_KEYS, _FORMAT)


def downgrade() -> None:
    op.execute("DELETE FROM deployment_choices WHERE key <> 'subscription_host'")
    _constraints(_OLD_KEYS, _OLD_FORMAT)
    op.alter_column(_TABLE, "value", type_=sa.String(260), existing_nullable=False)
