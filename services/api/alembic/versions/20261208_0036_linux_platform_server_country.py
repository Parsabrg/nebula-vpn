"""Devices: platform "linux". VPN servers: the country they are in.

Linux desktops registered as "windows" until the app sent "linux"; the
ones whose name says Linux are moved over.

A server's country (ISO 3166 alpha-2) is what the apps show its flag by;
until now they read it from the server's name, so "node-3" had none. Filled
when a server enrolls (install.sh reads it from the server's own address)
and changed in the admin panel. Existing servers start without one: the
apps keep reading the name until an administrator sets it.

Revision ID: 20261208_0036
Revises: 20261207_0035
Create Date: 2026-12-08
"""

import sqlalchemy as sa

from alembic import op

revision = "20261208_0036"
down_revision = "20261207_0035"
branch_labels = None
depends_on = None

_PLATFORM = "ck_devices_device_platform"
_COUNTRY = "ck_vpn_servers_country_format"


def upgrade() -> None:
    op.drop_constraint(op.f(_PLATFORM), "devices", type_="check")
    op.create_check_constraint(
        op.f(_PLATFORM), "devices", "platform IN ('android', 'windows', 'ios', 'linux')"
    )
    op.execute(
        "UPDATE devices SET platform = 'linux' WHERE platform = 'windows' "
        "AND (name ILIKE '%(linux)' OR name = 'linux device')"
    )
    op.add_column("vpn_servers", sa.Column("country", sa.String(2), nullable=True))
    op.create_check_constraint(
        op.f(_COUNTRY), "vpn_servers", "country IS NULL OR country ~ '^[A-Z]{2}$'"
    )


def downgrade() -> None:
    op.drop_constraint(op.f(_COUNTRY), "vpn_servers", type_="check")
    op.drop_column("vpn_servers", "country")
    op.execute("UPDATE devices SET platform = 'windows' WHERE platform = 'linux'")
    op.drop_constraint(op.f(_PLATFORM), "devices", type_="check")
    op.create_check_constraint(
        op.f(_PLATFORM), "devices", "platform IN ('android', 'windows', 'ios')"
    )
