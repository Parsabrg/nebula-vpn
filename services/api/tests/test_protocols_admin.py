"""Each server's protocols from the admin panel: read, change, and a finished
change acted on once (topology_admin/protocols_routes.py)."""

import asyncio
import json
from collections.abc import AsyncIterator, Callable
from contextlib import asynccontextmanager
from types import SimpleNamespace
from typing import cast
from uuid import UUID

import httpx
import pytest
from fastapi import FastAPI, HTTPException
from fastapi.testclient import TestClient
from test_relays_admin import HEADERS, FakeAuth

import nebula_api.protocol_changes as changes
import nebula_api.topology_admin.protocols_routes as routes
from nebula_api import server_cdn
from nebula_api.agent_client.client import (
    AgentClient,
    AgentProtocolJob,
    AgentProtocols,
    AgentRejected,
    AgentResponseInvalid,
    AgentUnreachable,
    SetDnsUpstreamsRequest,
    SetProtocolsRequest,
)
from nebula_api.auth.admin_service import AdminAuthService
from nebula_api.auth.http import install_auth_http_safeguards
from nebula_api.dns_provider import ProviderError
from nebula_api.relays import Relay
from nebula_api.settings import Settings

NL = UUID("33333333-3333-4333-8333-333333333333")
JOB = "b" * 32


class World:
    def __init__(self) -> None:
        self.host = "203.0.113.20"
        self.job: AgentProtocolJob | None = None
        self.sent: list[SetProtocolsRequest] = []
        self.dns: list[SetDnsUpstreamsRequest] = []
        self.acked: list[str] = []
        self.enabled: list[str] = []
        self.disabled: list[str] = []
        self.relays: tuple[Relay, ...] = ()
        self.reject: AgentRejected | None = None
        self.away = False
        self.old = False
        self.audited: list[str] = []
        self.seeded = 0


class FakeAgent:
    def __init__(self, world: World) -> None:
        self.world = world

    async def protocols(self) -> AgentProtocols | None:
        if self.world.away:
            raise AgentUnreachable("away")
        if self.world.old:
            return None
        return AgentProtocols.model_validate(
            {
                "protocols": [
                    {"name": "grpc", "enabled": True, "port": 8447},
                    {"name": "vmess", "enabled": False, "port": 8454},
                    {"name": "hysteria", "enabled": True, "port": 443},
                ],
                "xhttp_port": 443,
                "wg_port": 51820,
                "hop": "20000-50000",
                "job": self.world.job,
                "dns_upstreams": ["tcp://1.1.1.1:53"],
            }
        )

    async def set_dns_upstreams(self, request: SetDnsUpstreamsRequest) -> str:
        if self.world.reject is not None:
            raise self.world.reject
        self.world.dns.append(request)
        return JOB

    async def set_protocols(self, request: SetProtocolsRequest) -> str:
        if self.world.reject is not None:
            raise self.world.reject
        self.world.sent.append(request)
        return JOB

    async def ack_protocols(self, job: str) -> None:
        self.world.acked.append(job)


class FakeSession:
    def __init__(self, world: World) -> None:
        self.world = world

    def add(self, row: object) -> None:
        self.world.audited.append(cast(str, getattr(row, "reason_code", "")))

    async def commit(self) -> None:
        return None

    async def scalar(self, _: object) -> None:
        return None


@pytest.fixture
def world(monkeypatch: pytest.MonkeyPatch) -> World:
    seen = World()

    async def server(_sessions: object, server_id: UUID) -> object:
        if server_id != NL:
            raise HTTPException(status_code=404, detail="Server not found")
        return SimpleNamespace(
            id=NL,
            code="nl",
            agent_host=seen.host,
            agent_port=9443,
            cdn_host=None,
            cdn_ready=False,
        )

    async def relay_list(_request: object) -> tuple[Relay, ...]:
        return seen.relays

    async def enable(_sessions: object, *, server_code: str, protocol_profile_code: str) -> object:
        if protocol_profile_code.endswith("-adblock") and "vmess" in protocol_profile_code:
            raise ValueError("no such profile")
        seen.enabled.append(protocol_profile_code)
        return None

    async def disable(_sessions: object, *, server_code: str, protocol_profile_code: str) -> bool:
        seen.disabled.append(protocol_profile_code)
        return True

    monkeypatch.setattr(routes, "_server", server)
    monkeypatch.setattr(routes, "relay_list", relay_list)

    async def seed(_sessions: object) -> None:
        seen.seeded += 1

    monkeypatch.setattr(changes, "enable_server_capability", enable)
    monkeypatch.setattr(changes, "disable_server_capability", disable)
    monkeypatch.setattr(changes, "seed_direct_protocols", seed)
    return seen


def _admin(world: World, step_up: bool = True) -> TestClient:
    settings = Settings(env="test")
    app = FastAPI()
    app.state.settings = settings
    app.state.admin_auth_service = cast(AdminAuthService, FakeAuth(step_up))

    @asynccontextmanager
    async def session() -> AsyncIterator[FakeSession]:
        yield FakeSession(world)

    def build(host: str, port: int) -> AgentClient:
        @asynccontextmanager
        async def opened() -> AsyncIterator[FakeAgent]:
            yield FakeAgent(world)

        return cast(AgentClient, opened())

    app.state.dns_tunnel_sessions = session
    app.state.dns_tunnel_agents = build
    install_auth_http_safeguards(app, settings)
    app.include_router(routes.router)
    client = TestClient(app)
    client.cookies.set(settings.admin_cookie_name, "v1.session-canary")
    client.cookies.set(settings.admin_csrf_cookie_name, "v1.csrf-canary")
    return client


BODY = {"protocols": {"grpc": 8447, "hysteria": 443, "vmess": 8454}, "wg_port": 51820, "hop": ""}


def test_a_change_goes_to_the_agent_and_is_audited(world: World) -> None:
    with _admin(world) as client:
        response = client.post(f"/v1/admin/vpn-servers/{NL}/protocols", json=BODY, headers=HEADERS)
    assert response.status_code == 202
    assert response.json() == {"job": JOB}
    assert world.sent[0].protocols == BODY["protocols"]
    assert world.sent[0].hop == ""
    assert world.audited == ["protocols_changed"]


def test_a_finished_change_is_acted_on_once(world: World) -> None:
    world.job = AgentProtocolJob(
        job=JOB, state="done", enabled=["vmess-raw", "vmess-ws"], disabled=["vless-enc"]
    )
    with _admin(world) as client:
        view = client.get(f"/v1/admin/vpn-servers/{NL}/protocols").json()
    assert view["job"] == {"state": "done", "reason": None}
    assert {"name": "grpc", "enabled": True, "port": 8447, "port_fixed": None} in view["protocols"]
    assert view["hop"] == "20000-50000" and view["xhttp_port"] == 443
    assert world.enabled == ["vmess-raw", "vmess-ws"]  # the twins it has none of are skipped
    assert world.seeded == 1  # a joined server's VMess needs its profiles
    assert world.disabled == ["vless-enc", "vless-enc-adblock"]
    assert world.acked == [JOB]


def test_a_failed_change_changes_no_offer(world: World) -> None:
    world.job = AgentProtocolJob(job=JOB, state="failed", reason="'x' is not a port")
    with _admin(world) as client:
        view = client.get(f"/v1/admin/vpn-servers/{NL}/protocols").json()
    assert view["job"] == {"state": "failed", "reason": "'x' is not a port"}
    assert world.enabled == world.disabled == []
    assert world.acked == [JOB]


def test_fixed_ports_stay(world: World) -> None:
    world.host = routes.LOCAL_AGENT_HOST
    world.relays = (
        Relay(
            code="nl-via-ir",
            display_name="NL via IR",
            exit="nl",
            via="ir",
            host="198.51.100.9",
            ports={"vmess-raw": 10001, "hysteria2": 10002},
        ),
    )
    with _admin(world) as client:
        view = client.get(f"/v1/admin/vpn-servers/{NL}/protocols").json()
        fixed = {p["name"]: p["port_fixed"] for p in view["protocols"]}
        assert fixed == {
            "grpc": "the CDN route uses it",
            "vmess": "a relay forwards it",
            "hysteria": None,
        }
        moved = {**BODY, "protocols": {"grpc": 9000}}
        response = client.post(f"/v1/admin/vpn-servers/{NL}/protocols", json=moved, headers=HEADERS)
        assert response.status_code == 409
        assert response.json()["detail"] == "grpc: its port stays 8447, the CDN route uses it"
    # Hysteria2 moves: relays reach it on 8450 whatever its port. (A new
    # client: the change above rotated the CSRF token.)
    ok = {**BODY, "protocols": {"grpc": 8447, "hysteria": 8450}}
    with _admin(world) as client:
        response = client.post(f"/v1/admin/vpn-servers/{NL}/protocols", json=ok, headers=HEADERS)
    assert response.status_code == 202


@pytest.mark.parametrize(
    ("setup", "body", "code", "detail"),
    [
        (
            lambda w: None,
            {**BODY, "protocols": {"wireguard": 1}},
            422,
            "unknown protocol wireguard",
        ),
        (lambda w: None, {**BODY, "hop": "1-2"}, 422, None),
        (
            lambda w: setattr(w, "reject", AgentRejected(409, "a change is still being made")),
            BODY,
            409,
            "a change is still being made",
        ),
        (
            lambda w: setattr(
                w, "reject", AgentRejected(422, "port 22 is kept for the server itself")
            ),
            BODY,
            422,
            "port 22 is kept for the server itself",
        ),
        (lambda w: setattr(w, "reject", AgentRejected(500, "boom")), BODY, 502, "boom"),
        (lambda w: setattr(w, "away", True), BODY, 503, "server_unreachable"),
        (lambda w: setattr(w, "old", True), BODY, 409, "agent_too_old"),
    ],
)
def test_refusals(
    world: World,
    setup: Callable[[World], object],
    body: dict[str, object],
    code: int,
    detail: str | None,
) -> None:
    setup(world)
    with _admin(world) as client:
        response = client.post(f"/v1/admin/vpn-servers/{NL}/protocols", json=body, headers=HEADERS)
    assert response.status_code == code
    if detail is not None:
        assert response.json()["detail"] == detail
    assert world.audited == []


def test_owners_with_step_up_only(world: World) -> None:
    with _admin(world, step_up=False) as client:
        response = client.post(f"/v1/admin/vpn-servers/{NL}/protocols", json=BODY, headers=HEADERS)
        assert response.status_code == 403
        assert client.get(f"/v1/admin/vpn-servers/{UUID(int=1)}/protocols").status_code == 404
    assert world.sent == []


def test_an_unreachable_server_cannot_be_read(world: World) -> None:
    world.away = True
    with _admin(world) as client:
        response = client.get(f"/v1/admin/vpn-servers/{NL}/protocols")
    assert response.status_code == 503


def test_without_a_database_it_is_unavailable() -> None:
    settings = Settings(env="test")
    app = FastAPI()
    app.state.settings = settings
    app.state.admin_auth_service = cast(AdminAuthService, FakeAuth(True))
    install_auth_http_safeguards(app, settings)
    app.include_router(routes.router)
    with TestClient(app) as client:
        client.cookies.set(settings.admin_cookie_name, "v1.session-canary")
        assert client.get(f"/v1/admin/vpn-servers/{NL}/protocols").status_code == 503


def test_the_agent_client_speaks_the_agent_s_protocols_api() -> None:
    seen: list[tuple[str, object]] = []
    answers: dict[str, httpx.Response] = {}

    async def handler(request: httpx.Request) -> httpx.Response:
        seen.append((request.url.path, json.loads(request.content or b"{}")))
        return answers[request.url.path]

    async def scenario() -> None:
        client = AgentClient(
            agent_host="vpn1.internal",
            agent_port=9443,
            settings=Settings(),
            transport=httpx.MockTransport(handler),
        )
        state = {
            "protocols": [{"name": "grpc", "enabled": True, "port": 8447}],
            "xhttp_port": 443,
            "wg_port": 51820,
            "hop": "",
            "job": None,
        }
        answers["/v1/protocols/state"] = httpx.Response(200, json=state)
        answers["/v1/protocols"] = httpx.Response(202, json={"job": JOB})
        answers["/v1/protocols/ack"] = httpx.Response(204)
        async with client:
            read = await client.protocols()
            assert read is not None and read.protocols[0].port == 8447
            request = SetProtocolsRequest(protocols={"grpc": 8447}, wg_port=51820, hop="")
            assert await client.set_protocols(request) == JOB
            await client.ack_protocols(JOB)
            assert seen[1] == (
                "/v1/protocols",
                {"protocols": {"grpc": 8447}, "wg_port": 51820, "hop": ""},
            )
            assert seen[2] == ("/v1/protocols/ack", {"job": JOB})
            # An older agent, a refusal, and an answer that is not one.
            answers["/v1/protocols/state"] = httpx.Response(404)
            assert await client.protocols() is None
            answers["/v1/protocols/state"] = httpx.Response(200, json={"protocols": 1})
            with pytest.raises(AgentResponseInvalid):
                await client.protocols()
            answers["/v1/protocols/state"] = httpx.Response(500, json={"detail": "boom"})
            with pytest.raises(AgentRejected):
                await client.protocols()
            answers["/v1/protocols"] = httpx.Response(422, json={"detail": "port 22 is kept"})
            with pytest.raises(AgentRejected) as refused:
                await client.set_protocols(request)
            assert refused.value.detail == "port 22 is kept"
            answers["/v1/protocols"] = httpx.Response(202, json={})
            with pytest.raises(AgentResponseInvalid):
                await client.set_protocols(request)
            answers["/v1/protocols/ack"] = httpx.Response(422, json={"detail": "bad"})
            with pytest.raises(AgentRejected):
                await client.ack_protocols(JOB)

    asyncio.run(scenario())


def test_a_relay_s_ports_and_hysteria_s_8450_are_refused(world: World) -> None:
    world.relays = (
        Relay(
            code="de-via-nl",
            display_name="DE via NL",
            exit="de",
            via="nl",
            host="203.0.113.20",
            ports={"vless-tcp-tls": 10003},
        ),
    )
    with _admin(world) as client:
        moved = {**BODY, "protocols": {"vmess": 10002}}  # and 10003, its WebSocket port
        response = client.post(f"/v1/admin/vpn-servers/{NL}/protocols", json=moved, headers=HEADERS)
    assert response.status_code == 409
    assert response.json()["detail"] == "vmess: port 10003 is a relay's on this server"
    with _admin(world) as client:
        ss = {**BODY, "protocols": {"ss2022": 8450}}
        response = client.post(f"/v1/admin/vpn-servers/{NL}/protocols", json=ss, headers=HEADERS)
    assert response.status_code == 409
    assert world.sent == []


def test_the_usage_poll_acts_on_a_finished_change(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    from nebula_api.usage import poll

    seeded: list[str] = []

    async def seed_ss(_sessions: object) -> None:
        seeded.append("ss")

    checked: list[str] = []

    async def check(_sessions: object, code: str) -> None:
        checked.append(code)

    monkeypatch.setattr(server_cdn, "check", check)
    monkeypatch.setattr(changes, "seed_ss2022_protocol", seed_ss)
    monkeypatch.setattr(changes, "seed_ss2022_adblock_protocol", seed_ss)
    world.job = AgentProtocolJob(job=JOB, state="done", enabled=["shadowsocks-2022"])
    agent = cast(AgentClient, FakeAgent(world))
    asyncio.run(poll._finish_protocol_change(cast(object, None), agent, "nl"))  # type: ignore[arg-type]
    assert seeded == ["ss", "ss"]
    assert world.enabled == ["shadowsocks-2022", "shadowsocks-2022-adblock"]
    assert world.acked == [JOB]
    # Its CDN name is looked at in the same round.
    assert checked == ["nl"]
    # A server that does not answer: tried again at the next poll.
    world.away = True
    asyncio.run(poll._finish_protocol_change(cast(object, None), agent, "nl"))  # type: ignore[arg-type]
    assert world.acked == [JOB]


def test_the_tls_key_exchange_setting_is_shown_and_passed_on(world: World) -> None:
    with _admin(world) as client:
        shown = client.get(f"/v1/admin/vpn-servers/{NL}/protocols", headers=HEADERS).json()
        # An agent older than the setting reports none.
        assert (shown["tls_pq"], shown["tls_pq_active"]) == (None, False)
        response = client.post(
            f"/v1/admin/vpn-servers/{NL}/protocols",
            json={**BODY, "tls_pq": "on", "bbr": "off"},
            headers=HEADERS,
        )
        refused = client.post(
            f"/v1/admin/vpn-servers/{NL}/protocols",
            json={**BODY, "tls_pq": "maybe"},
            headers=HEADERS,
        )
    assert response.status_code == 202
    assert world.sent[0].tls_pq == "on"
    assert world.sent[0].bbr == "off"
    assert refused.status_code == 422


def test_upstreams_go_to_the_agent_and_are_audited(world: World) -> None:
    url = f"/v1/admin/vpn-servers/{NL}/dns-upstreams"
    with _admin(world) as client:
        assert client.get(f"/v1/admin/vpn-servers/{NL}/protocols").json()["dns_upstreams"] == [
            "tcp://1.1.1.1:53"
        ]
    with _admin(world) as client:
        response = client.post(url, json={"upstreams": ["tcp://9.9.9.9:53"]}, headers=HEADERS)
    assert response.status_code == 202
    assert world.dns[0].upstreams == ["tcp://9.9.9.9:53"]
    assert world.audited == ["dns_upstreams_changed"]
    with _admin(world) as client:
        assert client.post(url, json={"upstreams": []}, headers=HEADERS).status_code == 422
    world.reject = AgentRejected(409, "this server has no resolver of its own")
    with _admin(world) as client:
        response = client.post(url, json={"upstreams": ["tcp://9.9.9.9:53"]}, headers=HEADERS)
    assert response.status_code == 409
    assert response.json()["detail"] == "this server has no resolver of its own"
    with _admin(world, step_up=False) as client:
        response = client.post(url, json={"upstreams": ["tcp://9.9.9.9:53"]}, headers=HEADERS)
    assert response.status_code in (401, 403)


def test_a_joined_servers_cdn_name_is_turned_on_and_off(
    world: World, monkeypatch: pytest.MonkeyPatch
) -> None:
    token: list[str | None] = [None]
    knows = [False]
    failure: list[Exception] = []
    prepared: list[UUID] = []
    turned_off: list[UUID] = []

    async def request_token(_request: object) -> str | None:
        return token[0]

    async def prepare(_sessions: object, _settings: object, _secret: str, server_id: UUID) -> str:
        if failure:
            raise failure[0]
        prepared.append(server_id)
        return "cdn-nl.example.org"

    async def turn_off(_sessions: object, server_id: UUID) -> None:
        turned_off.append(server_id)

    seen = FakeAgent.protocols

    async def protocols(self: FakeAgent) -> AgentProtocols | None:
        state = await seen(self)
        return state and state.model_copy(update={"takes_cdn_name": knows[0]})

    monkeypatch.setattr(FakeAgent, "protocols", protocols)
    monkeypatch.setattr(routes, "request_token", request_token)
    monkeypatch.setattr(server_cdn, "prepare", prepare)
    monkeypatch.setattr(server_cdn, "turn_off", turn_off)
    page, cdn = f"/v1/admin/vpn-servers/{NL}/protocols", f"/v1/admin/vpn-servers/{NL}/cdn"

    def turn(on: bool, step_up: bool = True) -> tuple[int, str]:
        # A client each: the CSRF token is good for one change.
        with _admin(world, step_up) as client:
            answer = client.post(cdn, json={"on": on}, headers=HEADERS)
            return answer.status_code, answer.json().get("detail", "")

    def shown() -> dict[str, object] | None:
        with _admin(world) as client:
            return cast("dict[str, object] | None", client.get(page, headers=HEADERS).json()["cdn"])

    def problem() -> object:
        view = shown()
        assert view is not None
        return view["problem"]

    # What stands in the way, on the page and when tried.
    assert problem() == "agent_too_old"
    assert turn(True) == (409, "no_dns_provider")
    token[0] = "secret"
    assert turn(True) == (409, "agent_too_old")
    knows[0] = True
    assert problem() is None
    world.job = AgentProtocolJob(job=JOB, state="running")
    assert turn(True) == (409, "a change is still being made")
    world.job = None
    failure.append(ProviderError("cdn-nl.example.org is in use"))
    assert turn(True) == (409, "cdn-nl.example.org is in use")
    failure[0] = httpx.ConnectTimeout("")
    assert turn(True) == (409, "cloudflare_unreachable")
    failure.clear()
    assert (prepared, world.sent) == ([], [])

    assert (turn(True)[0], prepared) == (202, [NL])
    assert world.sent[0].cdn_name == "cdn-nl.example.org"
    assert world.sent[0].protocols == {"grpc": 8447, "hysteria": 443}
    assert (turn(False)[0], turned_off) == (202, [NL])
    assert world.audited == ["cdn_name_on", "cdn_name_off"]
    # The first server's names are on the CDN page.
    world.host = "172.30.101.1"
    assert shown() is None
    world.host = "203.0.113.9"
    assert turn(True, step_up=False)[0] == 403
