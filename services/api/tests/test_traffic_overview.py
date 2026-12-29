"""Who may read the Overview's traffic figures, and what an unread server says."""

from types import SimpleNamespace
from typing import Any, cast
from uuid import uuid4

from fastapi import FastAPI
from fastapi.testclient import TestClient
from test_relays_admin import FakeAuth

from nebula_api import traffic_overview
from nebula_api.auth.http import install_auth_http_safeguards
from nebula_api.settings import Settings

SETTINGS = Settings(env="test")


class FakeSession:
    async def __aenter__(self) -> "FakeSession":
        return self

    async def __aexit__(self, *_: object) -> None:
        return None

    async def execute(self, _statement: object) -> Any:
        return SimpleNamespace(all=lambda: [("a", "Alpha"), ("b", "Beta")])

    async def scalar(self, _statement: object) -> None:
        return None


def _client(*, signed_in: bool = True) -> TestClient:
    async def online_users(_now: object) -> set[object]:
        return {uuid4(), uuid4()}

    async def lately(_codes: list[str]) -> set[str]:
        return {"a"}

    app = FastAPI()
    app.state.settings = SETTINGS
    app.state.admin_auth_service = FakeAuth()
    app.state.dns_tunnel_sessions = FakeSession
    app.state.usage_service = SimpleNamespace(online_users=online_users)
    app.state.server_reads = SimpleNamespace(lately=lately)
    install_auth_http_safeguards(app, SETTINGS)
    app.include_router(traffic_overview.router)
    client = TestClient(app)
    if signed_in:
        client.cookies.set(SETTINGS.admin_cookie_name, "v1.session-canary")
    return client


def test_online_names_the_servers_nobody_could_read() -> None:
    body = _client().get("/v1/admin/traffic/online").json()
    assert body == {"online": 2, "unread_servers": ["Beta"]}


def test_nothing_is_shown_while_it_is_off() -> None:
    body = cast(dict[str, object], _client().get("/v1/admin/traffic/daily?days=7").json())
    assert (body["enabled"], body["servers"], body["items"]) == (False, [], [])
    assert _client().get("/v1/admin/traffic/daily?days=365").status_code == 422


def test_only_a_signed_in_administrator_may_read_them() -> None:
    for path in ("online", "daily"):
        assert _client(signed_in=False).get(f"/v1/admin/traffic/{path}").status_code == 401
