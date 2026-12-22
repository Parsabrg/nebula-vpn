"""Keep a credential's traffic figures per server.

A row remembered one last reading per credential, whichever server it came
from. A device keeps one WireGuard key everywhere, so with a peer on two
servers each poll compared one server's counter with the other's last
reading, took it for a restart, and added the whole counter again.

`agent_host` is the address the control plane reads the server at, unique per
server. Null for the rows there are: the first server to report a credential
takes its row over (`usage.service`), which for every credential but a
WireGuard key is the only server that has it. Totals already added up are
left as they are.

Revision ID: 20261222_0039
Revises: 20261214_0038
Create Date: 2026-12-22
"""

import sqlalchemy as sa

from alembic import op

revision = "20261222_0039"
down_revision = "20261214_0038"
branch_labels = None
depends_on = None

_TABLE = "credential_usage"


def upgrade() -> None:
    op.add_column(_TABLE, sa.Column("agent_host", sa.String(length=253), nullable=True))
    op.drop_constraint("one_row_per_credential", _TABLE, type_="unique")
    op.create_unique_constraint(
        "one_row_per_server_and_credential", _TABLE, ["agent_host", "protocol", "identity"]
    )


def downgrade() -> None:
    # One row per credential again: the newest keeps its reading and gets the
    # others' totals.
    op.execute(
        """
        WITH ranked AS (
            SELECT id,
                   row_number() OVER same AS place,
                   sum(rx_bytes) OVER (PARTITION BY protocol, identity) AS rx,
                   sum(tx_bytes) OVER (PARTITION BY protocol, identity) AS tx
            FROM credential_usage
            WINDOW same AS (
                PARTITION BY protocol, identity
                ORDER BY last_collected_at DESC NULLS LAST, id
            )
        ), kept AS (
            UPDATE credential_usage AS usage
            SET rx_bytes = ranked.rx, tx_bytes = ranked.tx
            FROM ranked
            WHERE ranked.id = usage.id AND ranked.place = 1
        )
        DELETE FROM credential_usage USING ranked
        WHERE ranked.id = credential_usage.id AND ranked.place > 1
        """
    )
    op.drop_constraint("one_row_per_server_and_credential", _TABLE, type_="unique")
    op.create_unique_constraint("one_row_per_credential", _TABLE, ["protocol", "identity"])
    op.drop_column(_TABLE, "agent_host")
