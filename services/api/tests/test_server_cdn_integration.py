"""Real-PostgreSQL proof of a joined server's own CDN name: picked and kept,
refused where it is taken, and handed out only once the server answered."""

import asyncio
import os
from collections.abc import AsyncIterator, Iterable
from contextlib import asynccontextmanager
from types import SimpleNamespace
from typing import Any
from uuid import UUID, uuid4

import httpx
import pytest
from sqlalchemy import delete, select

from nebula_api import dns_provider, server_cdn
from nebula_api.agent_client.client import AgentProtocols, AgentUnreachable
from nebula_api.db.engine import create_database_engine, create_session_factory
from nebula_api.dns_provider import Applied, CdnApplied, ProviderError
from nebula_api.dns_records import Record, ServerAddress
from nebula_api.models import VPNServer
from nebula_api.settings import Settings


@pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)
def test_a_servers_name_from_joining_to_apps(monkeypatch: pytest.MonkeyPatch) -> None:
    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    sessions = create_session_factory(engine)
    unique = uuid4().hex[:8]
    code, other = f"nl-{unique}", f"first-{unique}"
    name = f"cdn-{code}.example.org"
    settings = Settings(env="test", cdn_host="cf.example.org")
    records: list[tuple[str, str, bool]] = []
    ruled: list[bool] = []
    record_problem: list[str] = []
    rule_problem: list[str] = []
    asked: list[Any] = []
    away: list[int] = []
    state: dict[str, Any] = {"takes_cdn_name": True}
    answering = [False]

    async def zones(_: str) -> list[str]:
        return ["example.org"]

    async def apply(_: str, wanted: list[Record], *, create_only: bool = False) -> list[Applied]:
        records.append((wanted[0].name, wanted[0].value, create_only))
        if record_problem:
            return [Applied(wanted[0], None, record_problem[0])]
        return [Applied(wanted[0], "created", "created")]

    async def apply_cdn(
        _: str, _settings: Settings, known: Iterable[ServerAddress] = ()
    ) -> list[CdnApplied]:
        # The rules are made for every name saved, this one already among them.
        ruled.append(name in [s.cdn_host for s in known])
        return [CdnApplied(name, "origin rules", None, why, ok=False) for why in rule_problem]

    async def answers(_: str) -> bool:
        return answering[0]

    class Agent:
        async def protocols(self) -> AgentProtocols:
            if away:
                away.pop()
                raise AgentUnreachable("still installing")
            return AgentProtocols.model_validate(
                {
                    "protocols": [{"name": "grpc", "enabled": True, "port": 8447}],
                    "xhttp_port": 443,
                    "wg_port": 51820,
                    "hop": "",
                    "job": None,
                    **state,
                }
            )

        async def set_protocols(self, request: Any) -> str:
            asked.append(request)
            return "j"

    @asynccontextmanager
    async def agent(_host: str, _port: int) -> AsyncIterator[Agent]:
        yield Agent()

    monkeypatch.setattr(dns_provider, "zones", zones)
    monkeypatch.setattr(dns_provider, "apply", apply)
    monkeypatch.setattr(dns_provider, "apply_cdn", apply_cdn)
    monkeypatch.setattr(server_cdn, "answers", answers)
    monkeypatch.setattr(server_cdn, "_ASK_EVERY", 0.0)
    request: Any = SimpleNamespace(
        app=SimpleNamespace(state=SimpleNamespace(settings=settings, dns_tunnel_sessions=sessions)),
        headers=httpx.Headers({"host": "api.example.org"}),
    )

    async def saved(server_id: UUID) -> tuple[str | None, bool]:
        async with sessions() as session:
            row = (
                await session.execute(
                    select(VPNServer.cdn_host, VPNServer.cdn_ready).where(VPNServer.id == server_id)
                )
            ).one()
        return row[0], row[1]

    async def scenario() -> None:
        async with sessions() as session:
            nl = VPNServer(
                code=code,
                display_name="NL",
                agent_host="203.0.113.201",
                agent_port=9443,
                public_host=f"{code}.vpn.example.org",
            )
            first = VPNServer(
                code=other,
                display_name="First",
                agent_host=f"{other}.internal",
                agent_port=9443,
                public_host=f"{other}.example.org",
            )
            session.add_all([nl, first])
            await session.commit()

        # A joining server: told as soon as its agent answers.
        away.extend([1, 1])
        assert await server_cdn.give(sessions, settings, "s", agent, nl.id, every=0)  # type: ignore[arg-type]
        assert records == [(name, "203.0.113.201", True)] and ruled == [True]
        assert asked[0].cdn_name == name
        assert await saved(nl.id) == (name, False)

        # Not handed out until the server itself answered there.
        await server_cdn.check(sessions, code)
        assert (await server_cdn.routes(request))(code) == (None, None)
        answering[0] = True
        await server_cdn.check(sessions, code)
        assert await saved(nl.id) == (name, True)
        _, own = (await server_cdn.routes(request))(code)
        assert own is not None and own.host == name
        # The first server keeps the shared name and has none of its own.
        shared, own = (await server_cdn.routes(request))(other)
        assert shared is not None and shared.host == "cf.example.org" and own is None
        await server_cdn.check(sessions, other)
        with pytest.raises(ProviderError, match="only a joined server"):
            await server_cdn.prepare(sessions, settings, "s", first.id)
        with pytest.raises(ProviderError, match="no such server"):
            await server_cdn.prepare(sessions, settings, "s", uuid4())

        # Set up again (rebuilt): the same name, its record may now move, and
        # it waits for an answer again.
        assert await server_cdn.prepare(sessions, settings, "s", nl.id) == name
        assert records[-1][2] is False
        assert await saved(nl.id) == (name, False)

        # Off, then a name that is taken, points elsewhere or gets no rules.
        await server_cdn.turn_off(sessions, nl.id)
        assert await saved(nl.id) == (None, False)
        with pytest.raises(ProviderError, match="is in use"):
            await server_cdn.prepare(sessions, Settings(env="test", cdn_host=name), "s", nl.id)
        record_problem.append("this name already points somewhere else")
        with pytest.raises(ProviderError, match="points somewhere else"):
            await server_cdn.prepare(sessions, settings, "s", nl.id)
        assert await saved(nl.id) == (None, False)
        # Joining goes on without it.
        assert not await server_cdn.give(sessions, settings, "s", agent, nl.id)  # type: ignore[arg-type]
        record_problem.clear()
        rule_problem.append("too many rules")
        with pytest.raises(ProviderError, match="too many rules"):
            await server_cdn.prepare(sessions, settings, "s", nl.id)
        rule_problem.clear()

        # An agent too old for it is not asked; one that never answers is given up.
        count = len(asked)
        state["takes_cdn_name"] = False
        assert not await server_cdn.give(sessions, settings, "s", agent, nl.id, every=0)  # type: ignore[arg-type]
        away.extend([1] * 3)
        assert not await server_cdn.give(sessions, settings, "s", agent, nl.id, tries=3, every=0)  # type: ignore[arg-type]
        assert len(asked) == count

    async def run() -> None:
        try:
            await scenario()
        finally:
            async with sessions() as session:
                await session.execute(delete(VPNServer).where(VPNServer.code.in_([code, other])))
                await session.commit()
            await engine.dispose()

    asyncio.run(run())
