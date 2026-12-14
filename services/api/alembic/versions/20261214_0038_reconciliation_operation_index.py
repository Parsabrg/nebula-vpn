"""Reconciliation records: index the agent operation they point to.

Deleting an agent operation makes PostgreSQL check that no reconciliation
record still references it. Without an index on that column each check read
the whole table, so the weekly history prune hit the statement timeout on
its first batch of operations and pruned nothing after it.

Built concurrently: the table is large and the workers write to it all the
time.

Revision ID: 20261214_0038
Revises: 20261213_0037
Create Date: 2026-12-14
"""

from alembic import op

revision = "20261214_0038"
down_revision = "20261213_0037"
branch_labels = None
depends_on = None

_INDEX = "ix_reconciliation_records_agent_operation_id"


def upgrade() -> None:
    with op.get_context().autocommit_block():
        op.create_index(
            _INDEX,
            "reconciliation_records",
            ["agent_operation_id"],
            postgresql_concurrently=True,
            if_not_exists=True,
        )


def downgrade() -> None:
    with op.get_context().autocommit_block():
        op.drop_index(
            _INDEX,
            table_name="reconciliation_records",
            postgresql_concurrently=True,
            if_exists=True,
        )
