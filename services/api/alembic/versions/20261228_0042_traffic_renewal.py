"""A day of the month on which an account's allowance starts again.

Both columns empty, as every account starts, means it never does on its own.
`traffic_renews_at` is the next time it is due, so a day the server was off is
made up for once when it is back.

Revision ID: 20261228_0042
Revises: 20261228_0041
Create Date: 2026-12-28
"""

import sqlalchemy as sa

from alembic import op

revision = "20261228_0042"
down_revision = "20261228_0041"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.add_column("users", sa.Column("traffic_renewal_day", sa.SmallInteger(), nullable=True))
    op.add_column(
        "users", sa.Column("traffic_renews_at", sa.DateTime(timezone=True), nullable=True)
    )
    op.create_check_constraint(
        op.f("ck_users_traffic_renewal_day_range"),
        "users",
        "traffic_renewal_day BETWEEN 1 AND 31",
    )
    op.create_check_constraint(
        op.f("ck_users_traffic_renewal_pair"),
        "users",
        "(traffic_renewal_day IS NULL) = (traffic_renews_at IS NULL)",
    )


def downgrade() -> None:
    op.drop_constraint(op.f("ck_users_traffic_renewal_pair"), "users", type_="check")
    op.drop_constraint(op.f("ck_users_traffic_renewal_day_range"), "users", type_="check")
    op.drop_column("users", "traffic_renews_at")
    op.drop_column("users", "traffic_renewal_day")
