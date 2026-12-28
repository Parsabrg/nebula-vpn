"""CDN routes set in the panel: what is accepted, how they reach the routes
handed to apps, and (on PostgreSQL) that every value can actually be saved."""

import asyncio
import os
from types import SimpleNamespace
from typing import Any, cast
from uuid import uuid4

import pytest
from sqlalchemy import delete, text

from nebula_api import cdn_choices
from nebula_api.cdn import cdn_route_for
from nebula_api.cdn_choices import CdnChoices, ech, hosts, origin, validate
from nebula_api.dns_records import ServerAddress
from nebula_api.provisioning.client_credentials import to_xray_response
from nebula_api.provisioning.service import RequestXrayClientResult
from nebula_api.settings import Settings
from nebula_api.subscription import _routes


def _settings(**values: object) -> Settings:
    return Settings(env="test", **values)  # type: ignore[arg-type]


def test_names_are_cleaned_and_checked() -> None:
    assert hosts([" CDN.Example.org. ", "cdn.example.org", "", "b.example.net"], "x") == (
        "cdn.example.org,b.example.net"
    )
    for bad in ("not a name", "http://x.example", "x.example/path", "example", "-a.example"):
        with pytest.raises(ValueError, match="not a domain name"):
            hosts([bad], "CDN")


def test_ech_takes_a_lookup_or_a_key_list() -> None:
    assert ech("") == ""
    assert ech(" cloudflare-ech.com+udp://1.1.1.1 ") == "cloudflare-ech.com+udp://1.1.1.1"
    assert ech("ech.example+https://dns.example/dns-query")
    assert ech("AEX+DQBBpQAgACB/RU5fVklTSUJMRV9LRVlfMTIzNDU2Nzg=")
    for bad in ("hello", "x+ftp://1.1.1.1", "'; drop table"):
        with pytest.raises(ValueError, match="ECH"):
            ech(bad)


def test_a_name_goes_in_one_list_and_servers_must_exist() -> None:
    known = {"de", "nl"}
    values = validate(
        CdnChoices(cdn_hosts=["cdn.example.org"], cdn_servers=["de", "de", " nl "]), known
    )
    assert values["cdn_servers"] == "de,nl"
    with pytest.raises(ValueError, match="one list only"):
        validate(CdnChoices(cdn_hosts=["a.example.org"], other_cdn_hosts=["a.example.org"]), known)
    with pytest.raises(ValueError, match="no server with the code thr"):
        validate(CdnChoices(cdn_servers=["thr"]), known)


def test_origin_is_the_control_planes_tls_site() -> None:
    settings = _settings(cdn_origin_port=8445)
    servers = [
        ServerAddress("nl", "nl.example.org", "203.0.113.9", uuid4()),
        ServerAddress("de", "de.example.org", "172.30.101.1", uuid4()),
    ]
    assert origin(settings, servers) == "https://de.example.org:8445"
    assert origin(settings, []) is None


def _request(settings: Settings, host: str, forwarded: str = "") -> Any:
    headers = {"host": host, "x-forwarded-host": forwarded}
    return SimpleNamespace(
        app=SimpleNamespace(state=SimpleNamespace(settings=settings)), headers=headers
    )


def test_only_cloudflare_names_get_cloudflares_ech() -> None:
    settings = _settings(
        cdn_host="cf.example.org",
        other_cdn_hosts="other.example.net",
        cdn_ech="cloudflare-ech.com+udp://1.1.1.1",
    )
    through_cloudflare = cdn_route_for(_request(settings, "cf.example.org"))
    through_other = cdn_route_for(_request(settings, "other.example.net"))
    direct = cdn_route_for(_request(settings, "api.example.org"))
    assert through_cloudflare is not None and through_cloudflare.ech
    assert through_other is not None and through_other.host == "other.example.net"
    assert through_other.ech is None
    # A direct arrival goes through the first name, Cloudflare's first.
    assert direct is not None and direct.host == "cf.example.org"

    only_other = _settings(other_cdn_hosts="other.example.net")
    route = cdn_route_for(_request(only_other, "api.example.org"))
    assert route is not None and route.host == "other.example.net" and route.ech is None


def _credential(**values: Any) -> RequestXrayClientResult:
    fields: dict[str, Any] = {
        "client_id": uuid4(),
        "uuid": uuid4(),
        "server_address": "de.example.org",
        "port": 8445,
        "sni": "de.example.org",
        "transport": "xhttp",
        "transport_security": "tls",
        "path": "/xhttp",
        "service_name": None,
        "obfs_password": None,
        "ad_block": False,
    }
    return RequestXrayClientResult(**(fields | values))


def test_a_cdn_route_brings_the_servers_own_address_along() -> None:
    settings = _settings(cdn_host="cf.example.org", cdn_ech="cloudflare-ech.com+udp://1.1.1.1")
    route = cdn_route_for(_request(settings, "api.example.org"))
    sent = to_xray_response(_credential(), route)
    # What an app that does not know the field goes on using.
    assert (sent.server_address, sent.port, sent.sni) == ("cf.example.org", 443, "cf.example.org")
    assert sent.ech_config_list
    assert sent.direct is not None
    assert sent.direct.model_dump() == {
        "server_address": "de.example.org",
        "port": 8445,
        "sni": "de.example.org",
        "first": True,
    }
    # Nothing to add where the tunnel is direct already.
    assert to_xray_response(_credential(), None).direct is None
    assert to_xray_response(_credential(transport_security="reality"), route).direct is None


def test_the_administrator_says_which_route_comes_first() -> None:
    for order, first in (("direct", True), ("cdn", False)):
        settings = _settings(cdn_host="cf.example.org", route_order=order)
        sent = to_xray_response(_credential(), cdn_route_for(_request(settings, "api.example.org")))
        # The CDN's address stays in the main fields either way: older apps
        # know only those.
        assert sent.server_address == "cf.example.org"
        assert sent.direct is not None and sent.direct.first is first
        assert [name for _, name in _routes(sent, "DE")] == (
            ["DE", "DE (CDN)"] if first else ["DE (CDN)", "DE"]
        )


def test_a_database_not_up_yet_is_retried(monkeypatch: pytest.MonkeyPatch) -> None:
    calls: list[int] = []

    async def saved(_factory: object) -> dict[str, str]:
        calls.append(1)
        if len(calls) < 3:
            raise OSError("connection refused")
        return {"other_cdn_hosts": "x.example.net"}

    monkeypatch.setattr(cdn_choices, "saved", saved)
    app = SimpleNamespace(state=SimpleNamespace(settings=None))
    asyncio.run(cdn_choices.load_saved(app, _settings(), cast(Any, None), retry_seconds=0))
    assert len(calls) == 3
    assert app.state.settings.other_cdn_hosts == "x.example.net"


def test_saved_values_replace_the_environments(monkeypatch: pytest.MonkeyPatch) -> None:
    settings = _settings(cdn_host="env.example.org", route_order="cdn")

    async def saved(_factory: object) -> dict[str, str]:
        return {"cdn_host": "", "other_cdn_hosts": "x.example.net"}

    monkeypatch.setattr(cdn_choices, "saved", saved)
    effective = asyncio.run(cdn_choices.with_saved(settings, cast(Any, None)))
    assert effective.cdn_host == ""  # saved empty: none, whatever compose.env says
    assert effective.other_cdn_hosts == "x.example.net"
    assert effective.route_order == "cdn"  # never saved: compose.env's
    assert effective.cdn_names() == ["x.example.net"]


@pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)
def test_every_choice_can_be_saved_and_read_back() -> None:
    """The table's own checks: a pattern PostgreSQL cannot compile (a
    repetition count above 255), or `:name` read as a bind parameter, makes
    every insert fail -- the subscription link choice could never be saved."""

    from nebula_api.db.engine import create_database_engine, create_session_factory
    from nebula_api.models.topology import DeploymentChoice
    from nebula_api.subscription import SUBSCRIPTION_HOST

    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    factory = create_session_factory(engine)
    admin_id = uuid4()
    values = {
        "cdn_hosts": "cf.example.org,cf2.example.org",
        "other_cdn_hosts": "other.example.net",
        "cdn_ech": "cloudflare-ech.com+udp://1.1.1.1",
        "cdn_servers": "de,nl",
        "route_order": "direct",
    }

    async def scenario() -> None:
        async with engine.begin() as connection:
            await connection.execute(
                text(
                    "INSERT INTO admin_users "
                    "(id, email, email_normalized, password_hash, role, state) VALUES "
                    "(:id, :email, :email, 'cdn-test-hash', 'owner', 'active')"
                ),
                {"id": admin_id, "email": f"cdn-{admin_id.hex[:8]}@example.test"},
            )
        try:
            await cdn_choices.save(factory, values, admin_id)
            # Again, one value changed: the rest are left as they are.
            await cdn_choices.save(factory, {**values, "route_order": "cdn"}, admin_id)
            values["route_order"] = "cdn"
            assert await cdn_choices.saved(factory) == {
                cdn_choices.FIELDS[key]: value for key, value in values.items()
            }
            async with factory() as session, session.begin():
                session.add(
                    DeploymentChoice(id=uuid4(), key=SUBSCRIPTION_HOST, value="cdn.example.org")
                )
        finally:
            async with factory() as session, session.begin():
                await session.execute(delete(DeploymentChoice))
            async with engine.begin() as connection:
                await connection.execute(
                    text("DELETE FROM admin_users WHERE id = :id"), {"id": admin_id}
                )
            await engine.dispose()

    asyncio.run(scenario())


ROUTE_HEADERS = {"Origin": "http://localhost:3000", "X-CSRF-Token": "v1.csrf-canary"}


def _route_client(monkeypatch: pytest.MonkeyPatch, stored: dict[str, str]) -> Any:
    from fastapi import FastAPI
    from fastapi.testclient import TestClient
    from test_admin_link_and_join_routes import FakeAuth

    from nebula_api.auth.admin_service import AdminAuthService
    from nebula_api.auth.http import install_auth_http_safeguards

    settings = _settings(cdn_host="env.example.org", cdn_origin_port=8445)
    app = FastAPI()
    app.state.settings = settings
    app.state.base_settings = settings
    app.state.database_engine = object()
    app.state.admin_auth_service = cast(AdminAuthService, FakeAuth())
    install_auth_http_safeguards(app, settings)
    app.include_router(cdn_choices.router)

    async def saved(_factory: object) -> dict[str, str]:
        return dict(stored)

    async def servers(_factory: object) -> list[ServerAddress]:
        return [ServerAddress("de", "de.example.org", "172.30.101.1", uuid4())]

    async def save(_factory: object, values: dict[str, str], _admin: object) -> None:
        stored.update({cdn_choices.FIELDS[key]: value for key, value in values.items()})

    monkeypatch.setattr(cdn_choices, "create_session_factory", lambda _engine: object())
    monkeypatch.setattr(cdn_choices, "saved", saved)
    monkeypatch.setattr(cdn_choices, "servers", servers)
    monkeypatch.setattr(cdn_choices, "save", save)
    test_client = TestClient(app)
    test_client.cookies.set(settings.admin_cookie_name, "v1.session-canary")
    test_client.cookies.set(settings.admin_csrf_cookie_name, "v1.csrf-canary")
    return test_client, app


def test_the_page_shows_where_each_value_comes_from(monkeypatch: pytest.MonkeyPatch) -> None:
    c, _app = _route_client(monkeypatch, {})
    body = c.get("/v1/admin/cdn").json()
    assert body["cdn_hosts"] == ["env.example.org"]
    assert set(body["sources"].values()) == {"environment"}
    assert body["origin"] == "https://de.example.org:8445"
    assert body["server_codes"] == ["de"]


def test_saving_applies_at_once(monkeypatch: pytest.MonkeyPatch) -> None:
    stored: dict[str, str] = {}
    c, app = _route_client(monkeypatch, stored)
    put = c.post(
        "/v1/admin/cdn",
        json={
            "cdn_hosts": [],
            "other_cdn_hosts": ["Other.Example.net"],
            "cdn_servers": ["de"],
            "route_order": "cdn",
        },
        headers=ROUTE_HEADERS,
    )
    assert put.status_code == 204
    assert stored["other_cdn_hosts"] == "other.example.net"
    # The routes handed to apps use the new names without a restart.
    assert app.state.settings.cdn_names() == ["other.example.net"]
    assert app.state.settings.route_order == "cdn"
    assert c.get("/v1/admin/cdn").json()["sources"]["other_cdn_hosts"] == "saved"


@pytest.mark.parametrize(
    ("body", "message"),
    [
        ({"other_cdn_hosts": ["no spaces"]}, "not a domain name"),
        ({"route_order": "fastest"}, "route_order"),
        ({"cdn_servers": ["thr"]}, "no server with the code thr"),
        ({"cdn_ech": "not ech"}, "ECH"),
    ],
)
def test_bad_input_is_refused(
    monkeypatch: pytest.MonkeyPatch, body: dict[str, object], message: str
) -> None:
    stored: dict[str, str] = {}
    c, _app = _route_client(monkeypatch, stored)
    refused = c.post("/v1/admin/cdn", json=body, headers=ROUTE_HEADERS)
    assert refused.status_code == 422 and message in str(refused.json()["detail"])
    assert stored == {}
