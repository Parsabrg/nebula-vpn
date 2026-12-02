"""Alert settings from the admin panel, and what the health check is handed."""

import asyncio
import json
import os
import secrets
from pathlib import Path
from typing import cast
from uuid import UUID, uuid4

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy import text

from nebula_api.alert_settings import for_health_check, router
from nebula_api.auth.admin_service import AdminAuthService, AdminPrincipal
from nebula_api.auth.http import install_auth_http_safeguards
from nebula_api.db.engine import create_session_factory
from nebula_api.mail_settings import encrypt_secret
from nebula_api.models.types import AdminRole
from nebula_api.settings import Settings
from nebula_api.topology_admin.service import TopologyAdminService

ORIGIN = "http://localhost:3000"
HEADERS = {"Origin": ORIGIN, "X-CSRF-Token": "v1.csrf-canary"}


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
def test_saved_and_handed_to_the_health_check(tmp_path: Path) -> None:
    from nebula_api.db.engine import create_database_engine

    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    key_file = tmp_path / "settings_encryption_key"
    key_file.write_bytes(secrets.token_bytes(32))
    settings = Settings(env="test", settings_encryption_key_file=key_file)
    admin_id = uuid4()
    factory = create_session_factory(engine)

    def client(role: AdminRole = AdminRole.OWNER) -> TestClient:
        app = FastAPI()
        app.state.settings = settings
        app.state.admin_auth_service = cast(AdminAuthService, _Auth(admin_id, role))
        app.state.database_engine = engine
        app.state.topology_admin_service = TopologyAdminService(factory)
        install_auth_http_safeguards(app, settings)
        app.include_router(router)
        c = TestClient(app)
        c.cookies.set(settings.admin_cookie_name, "v1.session-canary")
        c.cookies.set(settings.admin_csrf_cookie_name, "v1.csrf-canary")
        return c

    def post(body: object, role: AdminRole = AdminRole.OWNER) -> int:
        with client(role) as c:
            return c.post("/v1/admin/alerts", json=body, headers=HEADERS).status_code

    def view() -> object:
        with client() as c:
            return c.get("/v1/admin/alerts").json()

    async def run(sql: str, **values: object) -> None:
        async with engine.begin() as connection:
            await connection.execute(text(sql), values)

    async def handed() -> dict[str, object]:
        return cast(dict[str, object], json.loads(await for_health_check(settings, factory)))

    clean = (
        "DELETE FROM deployment_choices WHERE key IN ('alert_email', 'alert_traffic_gb_per_day')"
    )
    asyncio.run(run(clean))
    asyncio.run(run("DELETE FROM mail_settings"))
    asyncio.run(
        run(
            "INSERT INTO admin_users (id, email, email_normalized, password_hash, role, state) "
            "VALUES (:id, :e, :e, 'alert-test-hash', 'owner', 'active')",
            id=admin_id,
            e=f"{admin_id.hex[:8]}@example.org",
        )
    )
    try:
        assert view() == {"alert_email": None, "traffic_gb_per_day": None}
        assert asyncio.run(handed()) == {
            "alert_email": None,
            "traffic_gb_per_day": None,
            "mail": None,
        }
        assert post({"alert_email": "ops@example.org", "traffic_gb_per_day": 120}) == 204
        assert post({"alert_email": "not an address", "traffic_gb_per_day": 1}) == 422
        assert post({"alert_email": "a@b.org", "traffic_gb_per_day": -1}) == 422
        # Owners only: alerts that go elsewhere hide problems.
        assert post({"alert_email": "off", "traffic_gb_per_day": 0}, AdminRole.OPERATOR) == 403
        assert view() == {"alert_email": "ops@example.org", "traffic_gb_per_day": 120}
        assert post({"alert_email": "OFF", "traffic_gb_per_day": 0}) == 204
        assert view() == {"alert_email": "off", "traffic_gb_per_day": 0}
        # With email set up in the panel, the health check gets its password.
        sealed = encrypt_secret(key_file.read_bytes(), 1, "panel-pass")
        asyncio.run(
            run(
                "INSERT INTO mail_settings (id, singleton, provider, email_from, smtp_host, "
                "smtp_port, smtp_username, smtp_security, secret) VALUES (:id, true, 'smtp', "
                "'p@example.org', 'smtp.example.org', 587, 'p@example.org', 'starttls', :s)",
                id=uuid4(),
                s=sealed,
            )
        )
        mail = cast(dict[str, object], asyncio.run(handed())["mail"])
        assert (mail["secret"], mail["smtp_host"]) == ("panel-pass", "smtp.example.org")
        with pytest.raises(ValueError):
            asyncio.run(for_health_check(Settings(env="test"), factory))
    finally:
        asyncio.run(run(clean))
        asyncio.run(run("DELETE FROM mail_settings"))
        asyncio.run(run("DELETE FROM admin_users WHERE id = :id", id=admin_id))
        asyncio.run(engine.dispose())
