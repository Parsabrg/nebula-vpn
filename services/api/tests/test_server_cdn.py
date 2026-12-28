"""Each joined server's own CDN name (server_cdn.py)."""

import asyncio
from types import SimpleNamespace
from typing import Any, cast
from uuid import uuid4

import httpx
import pytest
from fastapi import Request

from nebula_api import server_cdn
from nebula_api.agent_client.client import AgentProtocols
from nebula_api.dns_provider import cdn_rules
from nebula_api.dns_records import ServerAddress, needed
from nebula_api.provisioning.client_credentials import to_xray_response
from nebula_api.provisioning.service import RequestXrayClientResult
from nebula_api.settings import Settings
from nebula_api.subscription import _routes


def _settings(**given: Any) -> Settings:
    return Settings(env="test", **given)


def test_the_name_is_one_label_under_the_zone() -> None:
    zones = ["example.org", "other.net"]
    assert server_cdn.name_for("NL_2", "nl.vpn.example.org", zones) == "cdn-nl-2.example.org"
    assert server_cdn.name_for("nl", "nl.example.org", ["notexample.org"]) is None
    assert server_cdn.name_for("--", "nl.example.org", zones) is None


def test_the_first_servers_names_lead_to_it_alone_unless_listed() -> None:
    assert server_cdn.leads_there(_settings(), "de", "172.30.101.1")
    assert not server_cdn.leads_there(_settings(), "nl", "203.0.113.20")
    listed = _settings(cdn_servers="nl")
    assert server_cdn.leads_there(listed, "nl", "203.0.113.20")
    assert not server_cdn.leads_there(listed, "de", "172.30.101.1")


class _Rows:
    def __init__(self, rows: list[tuple[str, str, str | None, bool]]) -> None:
        self.rows = rows

    async def __aenter__(self) -> "_Rows":
        return self

    async def __aexit__(self, *_: object) -> None:
        return None

    async def execute(self, _: object) -> SimpleNamespace:
        return SimpleNamespace(all=lambda: self.rows)


def test_each_server_gets_its_own_route_and_only_once_it_answers() -> None:
    settings = _settings(cdn_host="cf.example.org", cdn_ech="ech")
    rows = _Rows(
        [
            ("de", "172.30.101.1", None, False),
            ("nl", "203.0.113.20", "cdn-nl.example.org", True),
            ("fi", "203.0.113.30", "cdn-fi.example.org", False),
        ]
    )
    # Arriving through the first server's name changes nothing for the others.
    request = cast(
        Request,
        SimpleNamespace(
            app=SimpleNamespace(
                state=SimpleNamespace(settings=settings, dns_tunnel_sessions=lambda: rows)
            ),
            headers=httpx.Headers({"host": "cf.example.org"}),
        ),
    )
    routes = asyncio.run(server_cdn.routes(request))
    shared, own = routes("de")
    assert shared is not None and shared.host == "cf.example.org" and own is None
    shared, own = routes("nl")
    assert shared is None and own is not None
    assert (own.host, own.ech, own.direct_first) == ("cdn-nl.example.org", "ech", True)
    assert routes("fi") == (None, None)


def _credential(**changed: Any) -> RequestXrayClientResult:
    return RequestXrayClientResult(
        **{
            "client_id": uuid4(),
            "uuid": uuid4(),
            "server_address": "nl.example.org",
            "port": 8445,
            "sni": "nl.example.org",
            "transport": "xhttp",
            "transport_security": "tls",
            "path": "/x",
            "service_name": None,
            "obfs_password": None,
            "ad_block": False,
            **changed,
        }
    )


@pytest.mark.parametrize("order", ["direct", "cdn"])
def test_the_servers_own_address_stays_the_main_one(order: str) -> None:
    # Released apps read server_address alone; they must not be moved.
    own = server_cdn.own_route(_settings(route_order=order), "cdn-nl.example.org")
    sent = to_xray_response(_credential(), None, own=own)
    assert (sent.server_address, sent.port, sent.direct) == ("nl.example.org", 8445, None)
    assert sent.cdn is not None
    assert (sent.cdn.server_address, sent.cdn.port) == ("cdn-nl.example.org", 443)
    assert sent.cdn.first is (order == "cdn")
    links = [(c.server_address, c.port, name) for c, name in _routes(sent, "NL")]
    both = [("nl.example.org", 8445, "NL"), ("cdn-nl.example.org", 443, "NL (CDN)")]
    assert links == (both if order == "direct" else both[::-1])
    for direct_only in ({"transport": "raw"}, {"transport_security": "reality"}):
        assert to_xray_response(_credential(**direct_only), None, own=own).cdn is None


def test_joined_servers_share_one_set_of_rules_and_keep_their_own_records() -> None:
    names = ["cdn-nl.example.org", "cdn-fi.example.org"]
    shared = cdn_rules("joined servers", 8445, 8447, hosts=names)
    assert [len(rules) for rules in shared.values()] == [2, 2]
    first = next(iter(shared.values()))[0]
    assert 'http.host in {"cdn-fi.example.org" "cdn-nl.example.org"}' in first["expression"]
    # The first server's rules stay as they were made.
    (one, *_), *_ = cdn_rules("cf.example.org", 8445, 8447).values()
    assert 'http.host eq "cf.example.org"' in one["expression"]
    records = needed(
        _settings(cdn_host="cf.example.org", public_ip="203.0.113.10"),
        [
            ServerAddress("de", "de.example.org", "172.30.101.1"),
            ServerAddress("nl", "nl.example.org", "203.0.113.20", cdn_host=names[0]),
        ],
        [],
    )
    found = {r.name: (r.value, r.proxied) for r in records}
    assert found[names[0]] == ("203.0.113.20", True)
    assert found["cf.example.org"] == ("203.0.113.10", True)


@pytest.mark.parametrize(("status", "works"), [(404, True), (526, False), (521, False)])
def test_ready_only_when_the_server_itself_answered(status: int, works: bool) -> None:
    transport = httpx.MockTransport(lambda _: httpx.Response(status))
    assert asyncio.run(server_cdn.answers("cdn-nl.example.org", transport)) is works


def _state(grpc: int = 8447, **given: Any) -> AgentProtocols:
    return AgentProtocols.model_validate(
        {
            "protocols": [
                {"name": "grpc", "enabled": True, "port": grpc},
                {"name": "vmess", "enabled": False, "port": 8454},
            ],
            "xhttp_port": 443,
            "wg_port": 51820,
            "hop": "",
            "job": None,
            "takes_cdn_name": True,
            **given,
        }
    )


def test_an_old_agent_or_a_moved_grpc_port_cannot_have_it() -> None:
    assert server_cdn.unfit(_state()) is None
    assert server_cdn.unfit(_state(takes_cdn_name=False)) == "agent_too_old"
    assert server_cdn.unfit(_state(grpc=9447)) == "grpc_port_moved"


def test_asking_the_server_keeps_everything_else_as_it_is() -> None:
    sent: list[Any] = []

    class Agent:
        async def set_protocols(self, request: Any) -> str:
            sent.append(request)
            return "j"

    asyncio.run(server_cdn.turn_on(cast(Any, Agent()), _state(), "cdn-nl.example.org"))
    assert sent[0].protocols == {"grpc": 8447}
    assert (sent[0].cdn_name, sent[0].wg_port, sent[0].bbr) == ("cdn-nl.example.org", 51820, None)
