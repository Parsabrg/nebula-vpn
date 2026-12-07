"""The admin email from Settings (admin_email_routes.py): saved on the
deployment, then sent to every running server, each one's outcome named."""

from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from types import SimpleNamespace
from typing import cast
from uuid import uuid4

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from test_relays_admin import HEADERS, FakeAuth

import nebula_api.topology_admin.admin_email_routes as routes
from nebula_api.agent_client.client import (
    AgentClient,
    AgentRejected,
    AgentUnreachable,
    SetAdminEmailRequest,
)
from nebula_api.auth.admin_service import AdminAuthService
from nebula_api.auth.http import install_auth_http_safeguards
from nebula_api.settings import Settings


class World:
    def __init__(self) -> None:
        self.deployment: SimpleNamespace | None = SimpleNamespace(admin_email="old@example.org")
        self.servers = [
            SimpleNamespace(id=uuid4(), code=code, agent_host=code, agent_port=9443)
            for code in ("de", "nl", "ir", "old")
        ]
        self.sent: list[tuple[str, str]] = []
        self.audited: list[str] = []
        self.committed = 0


class FakeAgent:
    def __init__(self, world: World, host: str) -> None:
        self.world, self.host = world, host

    async def set_admin_email(self, request: SetAdminEmailRequest) -> str:
        if self.host == "nl":
            raise AgentRejected(409, "a change is still being made")
        if self.host == "ir":
            raise AgentUnreachable("away")
        if self.host == "old":
            raise AgentRejected(404, "Not Found")
        self.world.sent.append((self.host, request.email))
        return "d" * 32


class FakeSession:
    def __init__(self, world: World) -> None:
        self.world = world

    async def scalar(self, _query: object) -> object:
        return self.world.deployment

    async def scalars(self, _query: object) -> list[SimpleNamespace]:
        return self.world.servers

    def add(self, row: object) -> None:
        self.world.audited.append(cast(str, getattr(row, "reason_code", "")))

    async def commit(self) -> None:
        self.world.committed += 1


@pytest.fixture
def world() -> World:
    return World()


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
            yield FakeAgent(world, host)

        return cast(AgentClient, opened())

    app.state.dns_tunnel_sessions = session
    app.state.dns_tunnel_agents = build
    install_auth_http_safeguards(app, settings)
    app.include_router(routes.router)
    client = TestClient(app)
    client.cookies.set(settings.admin_cookie_name, "v1.session-canary")
    client.cookies.set(settings.admin_csrf_cookie_name, "v1.csrf-canary")
    return client


URL = "/v1/admin/admin-email"


def test_the_email_is_read(world: World) -> None:
    with _admin(world) as client:
        assert client.get(URL).json() == {"email": "old@example.org"}
    world.deployment = None
    with _admin(world) as client:
        assert client.get(URL).json() == {"email": None}


def test_saved_then_sent_to_every_server_each_one_named(world: World) -> None:
    with _admin(world) as client:
        response = client.post(URL, json={"email": " ops@example.org "}, headers=HEADERS)
    assert response.status_code == 200
    assert response.json()["servers"] == [
        {"server_code": "de", "outcome": "sent"},
        {"server_code": "nl", "outcome": "busy"},
        {"server_code": "ir", "outcome": "unreachable"},
        {"server_code": "old", "outcome": "too_old"},
    ]
    assert world.deployment is not None and world.deployment.admin_email == "ops@example.org"
    assert world.sent == [("de", "ops@example.org")]
    assert world.audited == ["admin_email_changed"]


@pytest.mark.parametrize(
    "email", ["nobody", "a@example", "a b@example.org", "x@example.org -q", "-q@example.org"]
)
def test_a_malformed_address_is_refused(world: World, email: str) -> None:
    with _admin(world) as client:
        response = client.post(URL, json={"email": email}, headers=HEADERS)
    assert response.status_code == 422
    assert world.sent == [] and world.committed == 0


def test_step_up_and_an_uninitialised_deployment(world: World) -> None:
    with _admin(world, step_up=False) as client:
        response = client.post(URL, json={"email": "ops@example.org"}, headers=HEADERS)
    assert response.status_code in (401, 403)
    world.deployment = None
    with _admin(world) as client:
        response = client.post(URL, json={"email": "ops@example.org"}, headers=HEADERS)
    assert response.status_code == 409
