import asyncio
from collections.abc import Iterable
from datetime import UTC, datetime
from typing import Any, cast
from uuid import UUID, uuid4

from nebula_api.audit.service import AuditLogFilters, AuditLogService
from nebula_api.db.engine import SessionFactory
from nebula_api.models.operations import AuditLog

NOW = datetime(2026, 7, 20, 12, 0, tzinfo=UTC)


class ScalarRows:
    def __init__(self, values: Iterable[object]) -> None:
        self._values = list(values)

    def all(self) -> list[object]:
        return self._values


class ScriptedSession:
    def __init__(
        self,
        *,
        scalar_values: Iterable[object] = (),
        scalars_values: Iterable[Iterable[object]] = (),
        execute_values: Iterable[Iterable[tuple[UUID, str]]] = (),
    ) -> None:
        self.scalar_values = list(scalar_values)
        self.scalars_values = [list(values) for values in scalars_values]
        self.execute_values = [list(values) for values in execute_values]
        self.executed = 0

    async def __aenter__(self) -> "ScriptedSession":
        return self

    async def __aexit__(self, *_args: object) -> None:
        return None

    async def scalar(self, _statement: object) -> Any:
        return self.scalar_values.pop(0)

    async def scalars(self, _statement: object) -> ScalarRows:
        return ScalarRows(self.scalars_values.pop(0))

    async def stream_scalars(self, _statement: object) -> Any:
        values = self.scalars_values.pop(0)

        async def rows() -> Any:
            for value in values:
                yield value

        return rows()

    async def execute(self, _statement: object) -> ScalarRows:
        self.executed += 1
        return ScalarRows(self.execute_values.pop(0) if self.execute_values else [])


class ScriptedFactory:
    def __init__(self, *sessions: ScriptedSession) -> None:
        self.sessions = list(sessions)

    def __call__(self) -> ScriptedSession:
        return self.sessions.pop(0)


def audit_row(**overrides: object) -> AuditLog:
    defaults: dict[str, object] = dict(
        id=uuid4(),
        actor_kind="admin",
        actor_id=uuid4(),
        target_kind="user",
        target_id=uuid4(),
        event_code="identity_state_changed",
        outcome="succeeded",
        reason_code="disabled",
        request_id=uuid4(),
        recorded_at=NOW,
    )
    defaults.update(overrides)
    return AuditLog(**defaults)


def test_list_events_returns_page_with_total() -> None:
    row = audit_row()
    session = ScriptedSession(scalar_values=[1], scalars_values=[[row]])
    service = AuditLogService(cast(SessionFactory, ScriptedFactory(session)))

    page = asyncio.run(service.list_events(filters=AuditLogFilters(), limit=50, offset=0))

    assert page.total == 1
    assert page.items[0].id == row.id
    assert page.items[0].event_code == "identity_state_changed"


def test_list_events_bounds_limit_and_offset() -> None:
    session = ScriptedSession(scalar_values=[0], scalars_values=[[]])
    service = AuditLogService(cast(SessionFactory, ScriptedFactory(session)))

    page = asyncio.run(service.list_events(filters=AuditLogFilters(), limit=10_000, offset=-5))

    assert page.total == 0
    assert page.items == []


def test_list_events_applies_filters_without_error() -> None:
    session = ScriptedSession(scalar_values=[0], scalars_values=[[]])
    service = AuditLogService(cast(SessionFactory, ScriptedFactory(session)))

    filters = AuditLogFilters(
        actor_kind="admin",
        target_kind="user",
        event_code="identity_state_changed",
        outcome="succeeded",
        actor_id=UUID(int=1),
        target_id=UUID(int=2),
        recorded_after=NOW,
        recorded_before=NOW,
    )

    page = asyncio.run(service.list_events(filters=filters, limit=50, offset=0))

    assert page.total == 0


def test_list_events_defaults_missing_total_to_zero() -> None:
    session = ScriptedSession(scalar_values=[None], scalars_values=[[]])
    service = AuditLogService(cast(SessionFactory, ScriptedFactory(session)))

    page = asyncio.run(service.list_events(filters=AuditLogFilters(), limit=50, offset=0))

    assert page.total == 0


def test_export_events_returns_every_row_oldest_first() -> None:
    rows = [audit_row(), audit_row()]
    session = ScriptedSession(scalars_values=[rows])
    service = AuditLogService(cast(SessionFactory, ScriptedFactory(session)))

    async def collect() -> list[Any]:
        return [entry async for entry in service.export_events(until=NOW)]

    entries = asyncio.run(collect())

    assert [e.id for e in entries] == [r.id for r in rows]


def test_list_events_names_the_people_and_servers_on_the_page() -> None:
    admin_id, user_id = uuid4(), uuid4()
    rows = [
        audit_row(actor_id=admin_id, target_id=user_id),
        audit_row(actor_id=admin_id, target_kind="vpn_server"),
        audit_row(actor_kind="system", actor_id=None, target_kind="setting"),
    ]
    session = ScriptedSession(
        scalar_values=[3],
        scalars_values=[rows],
        execute_values=[
            [(admin_id, "owner@example.com")],
            [(user_id, "deleted-0bf1@deleted.invalid")],
        ],
    )
    service = AuditLogService(cast(SessionFactory, ScriptedFactory(session)))

    page = asyncio.run(service.list_events(filters=AuditLogFilters(), limit=50, offset=0))

    # admin, user and vpn_server: one lookup each; "system" and "setting" have none.
    assert session.executed == 3
    # A deleted account reads as one, not as its random placeholder address.
    assert page.names == {admin_id: "owner@example.com", user_id: "Deleted account"}


def test_an_account_whose_rows_are_gone_still_reads_as_deleted() -> None:
    user_id, device_id = uuid4(), uuid4()
    rows = [audit_row(target_id=user_id), audit_row(target_kind="device", target_id=device_id)]
    session = ScriptedSession(scalar_values=[2], scalars_values=[rows], execute_values=[[], [], []])
    service = AuditLogService(cast(SessionFactory, ScriptedFactory(session)))

    page = asyncio.run(service.list_events(filters=AuditLogFilters(), limit=50, offset=0))

    assert page.names[user_id] == "Deleted account"
    assert page.names[device_id] == "Deleted device"


def test_list_events_breaks_timestamp_ties_by_id() -> None:
    """Rows recorded in the same instant keep one order, so an offset page
    neither repeats nor skips one of them."""

    seen: list[Any] = []

    class Recording(ScriptedSession):
        async def scalars(self, statement: object) -> ScalarRows:
            seen.append(statement)
            return await super().scalars(statement)

    session = Recording(scalar_values=[0], scalars_values=[[]])
    service = AuditLogService(cast(SessionFactory, ScriptedFactory(session)))
    asyncio.run(service.list_events(filters=AuditLogFilters(), limit=10, offset=10))

    order = [str(clause) for clause in seen[0]._order_by_clauses]
    assert order == ["audit_logs.recorded_at DESC", "audit_logs.id DESC"]
