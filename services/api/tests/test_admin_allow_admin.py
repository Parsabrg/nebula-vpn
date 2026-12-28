"""Who may open the admin panel, from its Settings (admin_allow_routes.py):
read, change, and never a list that leaves out the admin asking."""

from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from types import SimpleNamespace
from typing import cast
from uuid import UUID

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from test_relays_admin import HEADERS, FakeAuth

import nebula_api.topology_admin.admin_allow_routes as routes
from nebula_api.agent_client.client import (
    AgentClient,
    AgentProtocols,
    AgentRejected,
    SetAdminAllowRequest,
)
from nebula_api.auth.admin_service import AdminAuthService
from nebula_api.auth.http import install_auth_http_safeguards
from nebula_api.settings import Settings

FIRST = UUID("11111111-1111-4111-8111-111111111111")
JOB = "c" * 32


class World:
    def __init__(self) -> None:
        self.allow: str | None = "any"
        self.sent: list[SetAdminAllowRequest] = []
        self.audited: list[str] = []
        self.reject: AgentRejected | None = None
        self.missing = False


class FakeAgent:
    def __init__(self, world: World) -> None:
        self.world = world

    async def protocols(self) -> AgentProtocols:
        return AgentProtocols.model_validate(
            {
                "protocols": [],
                "xhttp_port": 443,
                "wg_port": 51820,
                "hop": "",
                "job": None,
                "admin_allow": self.world.allow,
            }
        )

    async def set_admin_allow(self, request: SetAdminAllowRequest) -> str:
        if self.world.reject is not None:
            raise self.world.reject
        self.world.sent.append(request)
        return JOB

    async def ack_protocols(self, job: str) -> None:
        return None


class FakeSession:
    def __init__(self, world: World) -> None:
        self.world = world

    def add(self, row: object) -> None:
        self.world.audited.append(cast(str, getattr(row, "reason_code", "")))

    async def commit(self) -> None:
        return None

    async def scalar(self, _query: object) -> object:
        if self.world.missing:
            return None
        # The first server has no CDN name of its own to look at.
        if "cdn_ready" in str(getattr(_query, "whereclause", "")):
            return None
        return SimpleNamespace(id=FIRST, code="first", agent_host="172.30.101.1", agent_port=9443)


@pytest.fixture
def world() -> World:
    return World()


def _admin(world: World, client_host: str = "203.0.113.7", step_up: bool = True) -> TestClient:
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
    client = TestClient(app, client=(client_host, 50000))
    client.cookies.set(settings.admin_cookie_name, "v1.session-canary")
    client.cookies.set(settings.admin_csrf_cookie_name, "v1.csrf-canary")
    return client


URL = "/v1/admin/admin-allow"


def test_the_list_and_the_admin_s_address_are_read(world: World) -> None:
    with _admin(world) as client:
        body = client.get(URL).json()
    assert body == {"allow": "any", "your_address": "203.0.113.7", "job": None}


def test_a_list_with_the_admin_in_it_goes_to_the_first_server(world: World) -> None:
    with _admin(world) as client:
        response = client.post(
            URL, json={"allow": "198.51.100.0/24, 203.0.113.0/24"}, headers=HEADERS
        )
    assert response.status_code == 202
    assert world.sent[0].allow == "198.51.100.0/24, 203.0.113.0/24"
    assert world.audited == ["admin_allow_changed"]


@pytest.mark.parametrize(
    ("allow", "host"),
    [
        ("198.51.100.0/24", "203.0.113.7"),
        ("198.51.100.7", "testclient"),
        ("x, 10.0.0.0/8", "203.0.113.7"),
    ],
)
def test_a_list_that_locks_the_admin_out_is_refused(world: World, allow: str, host: str) -> None:
    with _admin(world, client_host=host) as client:
        response = client.post(URL, json={"allow": allow}, headers=HEADERS)
    assert response.status_code == 409
    assert "locked out" in response.json()["detail"] or "not known" in response.json()["detail"]
    assert world.sent == []


def test_any_is_always_allowed_and_the_server_has_the_last_word(world: World) -> None:
    with _admin(world, client_host="testclient") as client:
        assert client.post(URL, json={"allow": "any"}, headers=HEADERS).status_code == 202
    world.reject = AgentRejected(422, "any, or 1 to 32 addresses or ranges separated by commas")
    with _admin(world) as client:
        response = client.post(URL, json={"allow": "203.0.113.7, junk"}, headers=HEADERS)
    assert response.status_code == 422


def test_step_up_old_agents_and_no_first_server(world: World) -> None:
    with _admin(world, step_up=False) as client:
        assert client.post(URL, json={"allow": "any"}, headers=HEADERS).status_code in (401, 403)
    world.allow = None
    with _admin(world) as client:
        assert client.get(URL).json()["detail"] == "agent_too_old"
    world.missing = True
    with _admin(world) as client:
        assert client.get(URL).status_code == 404


def test_an_ipv4_mapped_address_is_the_ipv4_one() -> None:
    request = SimpleNamespace(client=SimpleNamespace(host="::ffff:203.0.113.7"))
    assert routes.your_address(request) == "203.0.113.7"  # type: ignore[arg-type]
    assert routes.lockout("203.0.113.0/24", "203.0.113.7") is None
