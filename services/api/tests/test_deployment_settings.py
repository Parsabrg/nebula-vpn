"""Settings changed from the panel: account requests open or closed, and the
device limit new accounts get."""

import asyncio
from typing import Any, cast
from uuid import uuid4

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from test_relays_admin import HEADERS, FakeAuth

from nebula_api import deployment_settings
from nebula_api.accounts import routes as account_routes
from nebula_api.accounts.service import AccountRequestsClosed
from nebula_api.auth.admin_service import AdminAuthService
from nebula_api.auth.http import install_auth_http_safeguards
from nebula_api.models.operations import Setting
from nebula_api.settings import Settings

SETTINGS = Settings(env="test", default_device_limit=3)


class _Rows:
    def __init__(self, rows: list[Setting]) -> None:
        self._rows = rows

    def all(self) -> list[Setting]:
        return self._rows


class FakeDatabase:
    """The settings table, and the audit events added."""

    def __init__(self) -> None:
        self.rows: dict[str, Setting] = {}
        self.audited: list[Any] = []
        self.executed: list[str] = []

    def __call__(self) -> "FakeDatabase":
        return self

    async def __aenter__(self) -> "FakeDatabase":
        return self

    async def __aexit__(self, *_: object) -> None:
        return None

    async def scalars(self, _statement: object) -> _Rows:
        return _Rows(list(self.rows.values()))

    async def scalar(self, statement: object) -> Setting | None:
        rendered = str(statement.compile(compile_kwargs={"literal_binds": True}))  # type: ignore[attr-defined]
        return next((row for key, row in self.rows.items() if f"'{key}'" in rendered), None)

    def add(self, value: object) -> None:
        if isinstance(value, Setting):
            self.rows[value.key] = value
        else:
            self.audited.append(value)

    async def execute(self, statement: object) -> None:
        self.executed.append(str(statement))

    async def flush(self) -> None:
        return None

    async def commit(self) -> None:
        return None


def _client(database: FakeDatabase, *, owner: bool = True) -> TestClient:
    app = FastAPI()
    app.state.settings = SETTINGS
    auth = FakeAuth(True)
    if not owner:
        from nebula_api.auth.admin_service import AdminPrincipal
        from nebula_api.models.types import AdminRole

        async def operator(_token: str) -> AdminPrincipal:
            return AdminPrincipal(uuid4(), uuid4(), AdminRole.OPERATOR, True, "totp")

        auth.principal = operator  # type: ignore[method-assign]
    app.state.admin_auth_service = cast(AdminAuthService, auth)
    app.state.dns_tunnel_sessions = database
    install_auth_http_safeguards(app, SETTINGS)
    app.include_router(deployment_settings.router)
    client = TestClient(app)
    client.cookies.set(SETTINGS.admin_cookie_name, "v1.session-canary")
    client.cookies.set(SETTINGS.admin_csrf_cookie_name, "v1.csrf-canary")
    return client


def test_nothing_saved_means_open_requests_and_the_environments_limit() -> None:
    with _client(FakeDatabase()) as client:
        body = client.get("/v1/admin/settings").json()
    assert body == {
        "account_requests_enabled": True,
        "default_device_limit": 3,
        "new_server_dns_tunnel": True,
        "daily_traffic": False,
    }


def test_an_owner_saves_them_and_each_change_is_audited() -> None:
    database = FakeDatabase()
    with _client(database) as client:
        response = client.post(
            "/v1/admin/settings",
            json={"account_requests_enabled": False, "default_device_limit": 5},
            headers=HEADERS,
        )
    assert response.status_code == 200
    assert response.json() == {
        "account_requests_enabled": False,
        "default_device_limit": 5,
        "new_server_dns_tunnel": True,
        "daily_traffic": False,
    }
    assert database.rows["account_requests_enabled"].boolean_value is False
    assert database.rows["default_device_limit"].integer_value == 5
    assert sorted(event.reason_code for event in database.audited) == [
        "account_requests_enabled",
        "default_device_limit",
    ]


def test_the_dns_tunnel_for_new_servers_is_saved_and_a_panel_without_it_keeps_it() -> None:
    database = FakeDatabase()
    with _client(database) as client:
        client.post(
            "/v1/admin/settings",
            json={
                "account_requests_enabled": True,
                "default_device_limit": 3,
                "new_server_dns_tunnel": False,
            },
            headers=HEADERS,
        )
    # A panel from before the setting sends only the first two.
    with _client(database) as client:
        kept = client.post(
            "/v1/admin/settings",
            json={"account_requests_enabled": True, "default_device_limit": 3},
            headers=HEADERS,
        ).json()
    assert database.rows["new_server_dns_tunnel"].boolean_value is False
    assert kept["new_server_dns_tunnel"] is False
    assert [event.reason_code for event in database.audited] == ["new_server_dns_tunnel"]


def test_daily_traffic_is_deleted_only_when_its_own_switch_turns_it_off() -> None:
    database = FakeDatabase()
    both = {"account_requests_enabled": True, "default_device_limit": 3}

    def save(**changed: object) -> dict[str, object]:
        with _client(database) as client:
            response = client.post("/v1/admin/settings", json=both | changed, headers=HEADERS)
        return cast(dict[str, object], response.json())

    assert save(daily_traffic=True)["daily_traffic"] is True
    # Another setting, from a page opened before it was turned on.
    assert save(default_device_limit=5)["daily_traffic"] is True
    assert database.executed == []
    assert save(daily_traffic=False)["daily_traffic"] is False
    assert database.executed == ["DELETE FROM server_daily_traffic"]
    assert [event.reason_code for event in database.audited].count("daily_traffic_enabled") == 2


def test_an_unchanged_value_is_not_written_or_audited() -> None:
    database = FakeDatabase()
    with _client(database) as client:
        client.post(
            "/v1/admin/settings",
            json={"account_requests_enabled": True, "default_device_limit": 3},
            headers=HEADERS,
        )
    assert database.rows == {}
    assert database.audited == []


@pytest.mark.parametrize("limit", [0, 101])
def test_a_limit_out_of_range_is_refused(limit: int) -> None:
    with _client(FakeDatabase()) as client:
        response = client.post(
            "/v1/admin/settings",
            json={"account_requests_enabled": True, "default_device_limit": limit},
            headers=HEADERS,
        )
    assert response.status_code == 422


def test_only_an_owner_may_change_them() -> None:
    with _client(FakeDatabase(), owner=False) as client:
        response = client.post(
            "/v1/admin/settings",
            json={"account_requests_enabled": False, "default_device_limit": 3},
            headers=HEADERS,
        )
    assert response.status_code == 403


def test_closed_requests_are_answered_in_words_the_app_can_translate(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    class Closed:
        async def submit_request(self, **_: object) -> None:
            raise AccountRequestsClosed()

    monkeypatch.setattr(account_routes, "_service", lambda _request: Closed())
    app = FastAPI()
    app.state.settings = SETTINGS
    app.include_router(account_routes.router)
    with TestClient(app) as client:
        response = client.post("/v1/account-requests/", json={"email": "a@example.org"})
    assert (response.status_code, response.json()["detail"]) == (403, "account_requests_closed")


def test_the_saved_limit_wins_over_the_environment() -> None:
    database = FakeDatabase()
    database.rows["default_device_limit"] = Setting(
        key="default_device_limit", value_type="integer", integer_value=7
    )
    current = asyncio.run(deployment_settings.read(cast(Any, database), SETTINGS))
    assert (current.account_requests_enabled, current.default_device_limit) == (True, 7)
