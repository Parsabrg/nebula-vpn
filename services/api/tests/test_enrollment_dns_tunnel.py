"""A new server's own DNS tunnel at enrollment, and its two records."""

import asyncio
from types import SimpleNamespace
from typing import Any
from uuid import uuid4

import pytest

from nebula_api import dns_provider, dns_tunnels, server_cdn
from nebula_api.dns_tunnels import TunnelEntry
from nebula_api.enrollment import routes
from nebula_api.settings import Settings

SETTINGS = Settings(env="test", api_public_url="https://api.example.org")


def _request(sessions: object) -> Any:
    return SimpleNamespace(app=SimpleNamespace(state=SimpleNamespace(dns_tunnel_sessions=sessions)))


def test_a_new_server_gets_its_tunnel_and_records(monkeypatch: pytest.MonkeyPatch) -> None:
    server_id = uuid4()
    applied: list[Any] = []

    async def give(_sessions: object, _settings: Settings, wanted: object) -> list[TunnelEntry]:
        assert wanted == server_id
        return [
            TunnelEntry(server_id, "nl", "nl.example.org", ["t-nl.example.org"], "k"),
            TunnelEntry(server_id, "nl", "nl.example.org", ["s1.example.org"], "k", "stormdns"),
        ]

    async def apply(_secret: str, records: list[Any], **_: object) -> list[Any]:
        applied.extend(records)
        return [SimpleNamespace(record=r, detail="created") for r in records]

    monkeypatch.setattr("nebula_api.dns_tunnels.give_default", give)

    async def a_token(_settings: Settings, _sessions: object) -> str:
        return "secret"

    monkeypatch.setattr(routes, "current_token", a_token)
    monkeypatch.setattr(dns_provider, "apply", apply)

    asyncio.run(routes._give_dns_tunnel(_request(object()), SETTINGS, server_id, "203.0.113.7"))
    assert [(r.name, r.type, r.value) for r in applied] == [
        ("t-nl.example.org", "NS", "ns-t-nl.example.org"),
        ("ns-t-nl.example.org", "A", "203.0.113.7"),
        ("s1.example.org", "NS", "ns-s1.example.org"),
        ("ns-s1.example.org", "A", "203.0.113.7"),
    ]

    # A private address (the first server's agent): records come from the
    # installer's dns-records --apply instead.
    applied.clear()
    asyncio.run(routes._give_dns_tunnel(_request(object()), SETTINGS, server_id, "172.30.101.1"))
    assert applied == []


def test_a_rebuilt_server_keeps_its_tunnels_and_their_records_move(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    server_id = uuid4()
    applied: list[Any] = []

    async def give(*_: object) -> list[TunnelEntry]:
        raise AssertionError("a rebuilt server is never given new tunnels")

    async def existing(_sessions: object) -> list[TunnelEntry]:
        return [
            TunnelEntry(server_id, "nl", "nl.example.org", ["t1.example.org"], "k"),
            TunnelEntry(uuid4(), "de", "de.example.org", ["t2.example.org"], "k"),
        ]

    async def a_token(_settings: Settings, _sessions: object) -> str:
        return "secret"

    async def apply(_secret: str, records: list[Any], **_: object) -> list[Any]:
        applied.extend(records)
        return [SimpleNamespace(record=r, detail="updated") for r in records]

    monkeypatch.setattr(dns_tunnels, "give_default", give)
    monkeypatch.setattr(dns_tunnels, "list_tunnels", existing)
    monkeypatch.setattr(routes, "current_token", a_token)
    monkeypatch.setattr(dns_provider, "apply", apply)

    asyncio.run(
        routes._give_dns_tunnel(
            _request(object()), SETTINGS, server_id, "203.0.113.9", rebuilt=True
        )
    )
    assert [(r.name, r.type, r.value) for r in applied] == [
        ("t1.example.org", "NS", "ns-t1.example.org"),
        ("ns-t1.example.org", "A", "203.0.113.9"),
    ]


def test_a_failure_never_fails_the_enrollment(monkeypatch: pytest.MonkeyPatch) -> None:
    async def broken(*_: object) -> None:
        raise RuntimeError("database away")

    monkeypatch.setattr("nebula_api.dns_tunnels.give_default", broken)
    asyncio.run(routes._give_dns_tunnel(_request(object()), SETTINGS, uuid4(), "203.0.113.7"))
    # And without the sessions the app normally has, nothing happens.
    asyncio.run(routes._give_dns_tunnel(_request(None), SETTINGS, uuid4(), "203.0.113.7"))


def test_the_tunnels_reach_the_new_server_once_its_agent_answers(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # The join comes before the agent runs: the first pushes fail, and the
    # tunnels go as soon as one gets through, not at the next sweep.
    answers = iter([False, False, True])
    asked: list[object] = []

    async def push(_sessions: object, _builder: object, server_id: object) -> bool:
        asked.append(server_id)
        return next(answers)

    monkeypatch.setattr(dns_tunnels, "push", push)
    server_id = uuid4()
    assert asyncio.run(dns_tunnels.push_when_up(_ANY, _ANY, server_id, every=0))
    assert asked == [server_id] * 3

    # An agent that never answers is left to the sweep.
    monkeypatch.setattr(dns_tunnels, "push", lambda *_: _false())
    assert not asyncio.run(dns_tunnels.push_when_up(_ANY, _ANY, server_id, tries=3, every=0))


def test_a_new_server_is_given_its_cdn_name_where_the_cdn_is_used(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    given: list[object] = []
    token: list[str | None] = ["secret"]

    async def give(_s: object, _settings: object, _t: str, _agents: object, wanted: object) -> bool:
        given.append(wanted)
        return True

    async def current_token(_settings: Settings, _sessions: object) -> str | None:
        if token == ["broken"]:
            raise RuntimeError("database away")
        return token[0]

    monkeypatch.setattr(server_cdn, "give", give)
    monkeypatch.setattr(routes, "current_token", current_token)
    request = _request(object())
    request.app.state.dns_tunnel_agents = object()
    server_id = uuid4()

    async def join(settings: Settings) -> None:
        await routes._give_cdn_name(request, settings, server_id)
        await asyncio.sleep(0)

    with_cdn = Settings(env="test", cdn_host="cf.example.org")
    asyncio.run(join(with_cdn))
    assert given == [server_id]
    # Not without Cloudflare's CDN or a token, and never a failed enrollment.
    asyncio.run(join(SETTINGS))
    for none in (None, "broken"):
        token[0] = none
        asyncio.run(join(with_cdn))
    assert given == [server_id]


_ANY: Any = object()


async def _false() -> bool:
    return False


def test_a_join_starts_the_push_only_with_tunnels_and_agents(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    server_id = uuid4()
    pushed: list[object] = []

    async def give(*_: object) -> list[TunnelEntry]:
        return [TunnelEntry(server_id, "nl", "nl.example.org", ["t-nl.example.org"], "k")]

    async def push_when_up(_sessions: object, _agents: object, wanted: object) -> bool:
        pushed.append(wanted)
        return True

    async def no_token(*_: object) -> None:
        return None

    monkeypatch.setattr(dns_tunnels, "give_default", give)
    monkeypatch.setattr(dns_tunnels, "push_when_up", push_when_up)
    monkeypatch.setattr(routes, "current_token", no_token)

    async def join(request: Any) -> None:
        await routes._give_dns_tunnel(request, SETTINGS, server_id, "203.0.113.7")
        await asyncio.gather(*routes._PUSHES)

    with_agents = SimpleNamespace(
        app=SimpleNamespace(
            state=SimpleNamespace(dns_tunnel_sessions=object(), dns_tunnel_agents=object())
        )
    )
    asyncio.run(join(with_agents))
    assert pushed == [server_id]
    # Without an agent client (no tunnels to tell anyone of), nothing starts.
    asyncio.run(join(_request(object())))
    assert pushed == [server_id]
