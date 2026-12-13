"""A new server's own DNS tunnel at enrollment, and its two records."""

import asyncio
from types import SimpleNamespace
from typing import Any
from uuid import uuid4

import pytest

from nebula_api import dns_provider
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


def test_a_failure_never_fails_the_enrollment(monkeypatch: pytest.MonkeyPatch) -> None:
    async def broken(*_: object) -> None:
        raise RuntimeError("database away")

    monkeypatch.setattr("nebula_api.dns_tunnels.give_default", broken)
    asyncio.run(routes._give_dns_tunnel(_request(object()), SETTINGS, uuid4(), "203.0.113.7"))
    # And without the sessions the app normally has, nothing happens.
    asyncio.run(routes._give_dns_tunnel(_request(None), SETTINGS, uuid4(), "203.0.113.7"))
