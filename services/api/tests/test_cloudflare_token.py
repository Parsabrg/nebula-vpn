"""The Cloudflare token from the admin panel: tried, sealed, and preferred."""

import asyncio
import functools
import os
import secrets
from pathlib import Path
from typing import cast
from uuid import UUID, uuid4

import httpx
import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy import text

from nebula_api import dns_provider
from nebula_api.auth.admin_service import AdminAuthService, AdminPrincipal
from nebula_api.auth.http import install_auth_http_safeguards
from nebula_api.cloudflare_token import current_token, router
from nebula_api.db.engine import create_session_factory
from nebula_api.models.types import AdminRole
from nebula_api.settings import Settings

ORIGIN = "http://localhost:3000"
HEADERS = {"Origin": ORIGIN, "X-CSRF-Token": "v1.csrf-canary"}
GOOD = "good-token-0123456789abcdef"


def _cloudflare(request: httpx.Request) -> httpx.Response:
    bearer = request.headers["authorization"].removeprefix("Bearer ")
    if bearer == GOOD:
        return httpx.Response(200, json={"success": True, "result": [{"name": "example.org"}]})
    if bearer == "empty-token-0123456789abcdef":
        return httpx.Response(200, json={"success": True, "result": []})
    return httpx.Response(
        400, json={"success": False, "errors": [{"message": "Invalid API Token"}]}
    )


@pytest.fixture
def cloudflare(monkeypatch: pytest.MonkeyPatch) -> None:
    real = httpx.AsyncClient
    monkeypatch.setattr(
        httpx, "AsyncClient", functools.partial(real, transport=httpx.MockTransport(_cloudflare))
    )


def test_a_token_is_tried_by_listing_its_zones(cloudflare: None) -> None:
    assert asyncio.run(dns_provider.zones(GOOD)) == ["example.org"]
    with pytest.raises(dns_provider.ProviderError, match="Invalid API Token"):
        asyncio.run(dns_provider.zones("bad-token-0123456789abcdef"))


def test_cloudflare_unreachable_is_said_so(monkeypatch: pytest.MonkeyPatch) -> None:
    def down(_request: httpx.Request) -> httpx.Response:
        raise httpx.ConnectError("no route")

    real = httpx.AsyncClient
    monkeypatch.setattr(
        httpx, "AsyncClient", functools.partial(real, transport=httpx.MockTransport(down))
    )
    with pytest.raises(dns_provider.ProviderError, match="could not be reached"):
        asyncio.run(dns_provider.zones(GOOD))


class _Auth:
    def __init__(self, admin_id: UUID, role: AdminRole = AdminRole.OWNER) -> None:
        self.admin_id, self.role = admin_id, role

    async def principal(self, _token: str) -> AdminPrincipal:
        return AdminPrincipal(self.admin_id, uuid4(), self.role, True, "totp")

    async def validate_and_rotate_csrf(self, _s: str, _c: str) -> str:
        return "v1.csrf-replacement"


@pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)
def test_saved_in_the_panel_and_preferred(tmp_path: Path, cloudflare: None) -> None:
    from nebula_api.db.engine import create_database_engine

    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    key_file = tmp_path / "settings_encryption_key"
    key_file.write_bytes(secrets.token_bytes(32))
    installer = tmp_path / "cloudflare_dns_token"
    installer.write_text("installer-token\n", encoding="utf-8")
    settings = Settings(
        env="test", settings_encryption_key_file=key_file, cloudflare_dns_token_file=installer
    )
    admin_id = uuid4()
    sessions = create_session_factory(engine)

    def client(role: AdminRole, the_settings: Settings = settings) -> TestClient:
        app = FastAPI()
        app.state.settings = the_settings
        app.state.admin_auth_service = cast(AdminAuthService, _Auth(admin_id, role))
        app.state.database_engine = engine
        install_auth_http_safeguards(app, the_settings)
        app.include_router(router)
        c = TestClient(app)
        c.cookies.set(the_settings.admin_cookie_name, "v1.session-canary")
        c.cookies.set(the_settings.admin_csrf_cookie_name, "v1.csrf-canary")
        return c

    def post(body: object, path: str = "", role: AdminRole = AdminRole.OWNER) -> object:
        with client(role) as c:
            answer = c.post(f"/v1/admin/dns-records/token{path}", json=body, headers=HEADERS)
            return answer.json()["detail"] if answer.status_code == 422 else answer.status_code

    def source() -> object:
        with client(AdminRole.OWNER) as c:
            return c.get("/v1/admin/dns-records/token").json()["source"]

    async def run(sql: str, **values: object) -> None:
        async with engine.begin() as connection:
            await connection.execute(text(sql), values)

    asyncio.run(run("DELETE FROM cloudflare_token"))
    asyncio.run(
        run(
            "INSERT INTO admin_users (id, email, email_normalized, password_hash, role, state) "
            "VALUES (:id, :e, :e, 'cf-test-hash', 'owner', 'active')",
            id=admin_id,
            e=f"{admin_id.hex[:8]}@example.org",
        )
    )
    try:
        assert source() == "installer"
        assert asyncio.run(current_token(settings, sessions)) == "installer-token"
        # Owners only: the token can point every name elsewhere.
        assert post({"token": GOOD}, role=AdminRole.OPERATOR) == 403
        assert post({"token": "bad-token-0123456789abcdef"}) == "token_rejected"
        assert post({"token": "empty-token-0123456789abcdef"}) == "token_sees_no_zone"
        with client(AdminRole.OWNER) as c:
            saved = c.post("/v1/admin/dns-records/token", json={"token": GOOD}, headers=HEADERS)
        assert saved.json() == {"zones": ["example.org"]}
        assert source() == "panel"
        assert asyncio.run(current_token(settings, sessions)) == GOOD
        # Sealed: a different settings key cannot open it; the installer's stands.
        other_key = tmp_path / "other_key"
        other_key.write_bytes(secrets.token_bytes(32))
        other = settings.model_copy(update={"settings_encryption_key_file": other_key})
        assert asyncio.run(current_token(other, sessions)) == "installer-token"
        # Without a settings key, none can be saved.
        with client(AdminRole.OWNER, Settings(env="test")) as c:
            answer = c.post("/v1/admin/dns-records/token", json={"token": GOOD}, headers=HEADERS)
            assert answer.status_code == 409
        assert post({}, "/reset") == 204
        assert source() == "installer"
        without = settings.model_copy(update={"cloudflare_dns_token_file": None})
        assert asyncio.run(current_token(without, sessions)) is None
    finally:
        asyncio.run(run("DELETE FROM cloudflare_token"))
        asyncio.run(run("DELETE FROM admin_users WHERE id = :id", id=admin_id))
        asyncio.run(engine.dispose())
