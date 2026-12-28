"""Making the DNS records at Cloudflare: the provider against a fake
Cloudflare API, and the panel's apply action."""

import asyncio
import functools
import json
from pathlib import Path
from typing import Any
from unittest.mock import AsyncMock, MagicMock

import httpx
import pytest
from test_dns_records import _admin_client, installer_token
from test_relays_admin import HEADERS

import nebula_api.topology_admin.dns_records_routes as routes
from nebula_api import cloudflare_token, dns_provider
from nebula_api.dns_records import UNKNOWN_ADDRESS, Record, judge
from nebula_api.settings import Settings

PANEL = Record("panel.vpn.example.org", "A", "198.51.100.7", "control-plane", server_code="de-1")
CDN = Record("cdn.example.org", "A", "198.51.100.7", "cdn", proxied=True, server_code="de-1")
TUNNEL = Record("t.example.org", "NS", "ns-t.example.org", "dns-tunnel", server_code="nl")


class FakeCloudflare:
    """Holds zones example.org (z1) and vpn.example.org (z2); cdn.example.org
    already has a record pointing elsewhere."""

    def __init__(self) -> None:
        self.calls: list[tuple[str, str, Any]] = []
        self.zones = {"example.org": "z1", "vpn.example.org": "z2"}
        self.existing = {("cdn.example.org", "A"): "r-cdn"}
        self.content: dict[str, str] = {}

    def __call__(self, request: httpx.Request) -> httpx.Response:
        assert request.headers["authorization"] == "Bearer secret-token"
        path = request.url.path.removeprefix("/client/v4")
        body = json.loads(request.content) if request.content else None
        self.calls.append((request.method, path, body))
        if path == "/zones":
            zone = self.zones.get(request.url.params["name"])
            return httpx.Response(
                200, json={"success": True, "result": [{"id": zone}] if zone else []}
            )
        if request.method == "GET":
            found = self.existing.get((request.url.params["name"], request.url.params["type"]))
            return httpx.Response(
                200,
                json={
                    "success": True,
                    "result": [{"id": found, "content": self.content.get(found, "203.0.113.250")}]
                    if found
                    else [],
                },
            )
        if body and body["name"] == "t.example.org":
            return httpx.Response(
                400, json={"success": False, "errors": [{"message": "NS records are not allowed"}]}
            )
        return httpx.Response(200, json={"success": True, "result": {"id": "new"}})


async def _cdn_set(_key: str, _settings: Settings, _known: object) -> list[dns_provider.CdnApplied]:
    return [dns_provider.CdnApplied("cdn.example.org", "origin rules", None, "already in place")]


async def _cdn_audit(*_args: object, **_kwargs: object) -> None:
    return None


def _fake(monkeypatch: pytest.MonkeyPatch) -> FakeCloudflare:
    fake = FakeCloudflare()
    real = httpx.AsyncClient
    monkeypatch.setattr(
        httpx,
        "AsyncClient",
        functools.partial(real, transport=httpx.MockTransport(fake)),
    )
    return fake


def test_records_are_created_or_corrected_in_the_closest_zone(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _fake(monkeypatch)
    unknown = Record("nl.vpn.example.org", "A", UNKNOWN_ADDRESS, "server", server_code="nl")
    applied = asyncio.run(dns_provider.apply("secret-token", [PANEL, CDN, TUNNEL, unknown]))

    assert [(a.record.name, a.change, a.detail) for a in applied] == [
        ("panel.vpn.example.org", "created", "created"),
        ("cdn.example.org", "updated", "updated"),
        ("t.example.org", None, "NS records are not allowed"),
        ("nl.vpn.example.org", None, "this server's address is unknown"),
    ]
    writes = [(m, p, b) for m, p, b in fake.calls if m in {"POST", "PUT"}]
    assert writes[0] == (
        "POST",
        "/zones/z2/dns_records",
        {
            "type": "A",
            "name": "panel.vpn.example.org",
            "content": "198.51.100.7",
            "ttl": 1,
            "proxied": False,
        },
    )
    assert writes[1][0:2] == ("PUT", "/zones/z1/dns_records/r-cdn")
    assert writes[1][2]["proxied"] is True
    # NS records carry no proxy flag; each zone is looked up once.
    assert "proxied" not in writes[2][2]
    assert len([p for _, p, _ in fake.calls if p == "/zones"]) == 5


def test_the_token_is_read_from_its_file_and_empty_means_none(tmp_path: Path) -> None:
    path = tmp_path / "cloudflare_dns_token"
    settings = Settings(env="test", cloudflare_dns_token_file=path)
    assert dns_provider.token(settings) is None
    path.write_text("")
    assert dns_provider.token(settings) is None
    path.write_text(" secret-token\n")
    assert dns_provider.token(settings) == "secret-token"


def test_without_a_token_the_panel_offers_nothing_to_apply(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    with _admin_client(monkeypatch) as client:
        assert client.get("/v1/admin/dns-records").json()["provider"] is None
        assert (
            client.post("/v1/admin/dns-records/apply", json={}, headers=HEADERS).status_code == 409
        )


def test_apply_fixes_only_the_wrong_records_and_audits_each_change(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    token_file = tmp_path / "cloudflare_dns_token"
    token_file.write_text("secret-token")
    sent: list[list[Record]] = []
    audited: list[dict[str, Any]] = []
    fixed: set[str] = set()

    async def apply(key: str, records: list[Record]) -> list[dns_provider.Applied]:
        assert key == "secret-token"
        sent.append(records)
        fixed.update(r.name for r in records)
        return [dns_provider.Applied(r, "created", "created") for r in records]

    async def audit(
        _sessions: object, applied: list[dns_provider.Applied], _known: object, **kw: Any
    ) -> None:
        audited.append({"names": [a.record.name for a in applied], **kw})

    async def check(records: list[Record]) -> list[Any]:
        return [
            judge(
                r,
                ["104.21.1.1"]
                if r.proxied
                else [r.value]
                if r.name in fixed or not r.name.startswith("nl.")
                else [],
            )
            for r in records
        ]

    with _admin_client(monkeypatch) as client:
        settings = client.app.state.settings.model_copy(  # type: ignore[attr-defined]
            update={"cloudflare_dns_token_file": token_file}
        )
        client.app.state.settings = settings  # type: ignore[attr-defined]
        monkeypatch.setattr(routes, "check", check)
        monkeypatch.setattr(routes, "apply", apply)
        monkeypatch.setattr(routes, "audit", audit)
        monkeypatch.setattr(routes, "apply_cdn", _cdn_set)
        monkeypatch.setattr(routes, "audit_cdn", _cdn_audit)
        assert client.get("/v1/admin/dns-records").json()["provider"] == "cloudflare"
        response = client.post("/v1/admin/dns-records/apply", json={}, headers=HEADERS)

    assert response.status_code == 200
    body = response.json()
    assert [r.name for r in sent[0]] == ["nl.vpn.example.org"]
    assert body["applied"] == [
        {
            "name": "nl.vpn.example.org",
            "type": "A",
            "change": "created",
            "detail": "created",
            "ok": True,
        },
        # The CDN route's settings, which the public DNS cannot show.
        {
            "name": "cdn.example.org",
            "type": "origin rules",
            "change": None,
            "detail": "already in place",
            "ok": True,
        },
    ]
    assert all(item["ok"] for item in body["items"])
    assert audited[0]["names"] == ["nl.vpn.example.org"]
    assert audited[0]["admin_id"] is not None


def test_the_cli_applies_then_reports_and_needs_a_token(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    from test_dns_records import SERVERS, SETTINGS

    import nebula_api.cli as cli

    engine = MagicMock()
    engine.dispose = AsyncMock()
    token_file = tmp_path / "cloudflare_dns_token"
    settings = SETTINGS.model_copy(update={"cloudflare_dns_token_file": token_file})
    monkeypatch.setattr(cli, "Settings", lambda: settings)
    monkeypatch.setattr(cli, "_build_engine", lambda _settings: engine)
    monkeypatch.setattr(cli, "create_session_factory", lambda _engine: object())
    monkeypatch.setattr(cloudflare_token, "current_token", installer_token)

    async def no_saved_cdn(settings: object, _sessions: object) -> object:
        return settings

    monkeypatch.setattr(cli, "with_saved_cdn", no_saved_cdn)
    fixed: set[str] = set()
    audited: list[dict[str, Any]] = []

    async def servers(_sessions: object) -> list[Any]:
        return SERVERS[:2]

    async def no_tunnels(_sessions: object) -> list[Any]:
        return []

    async def check(records: list[Record]) -> list[Any]:
        return [
            judge(
                r,
                ["104.21.1.1"]
                if r.proxied
                else [r.value]
                if r.name in fixed or not r.name.startswith("nl.")
                else [],
            )
            for r in records
        ]

    async def apply(_key: str, records: list[Record]) -> list[dns_provider.Applied]:
        fixed.update(r.name for r in records)
        return [dns_provider.Applied(r, "created", "created") for r in records]

    async def audit(_s: object, applied: list[dns_provider.Applied], _k: object, **kw: Any) -> None:
        audited.append({"n": len(applied), **kw})

    monkeypatch.setattr(cli, "dns_record_servers", servers)
    monkeypatch.setattr(cli, "list_tunnels", no_tunnels)
    monkeypatch.setattr(cli, "check_dns_records", check)
    monkeypatch.setattr(dns_provider, "apply", apply)
    monkeypatch.setattr(dns_provider, "audit", audit)
    monkeypatch.setattr(dns_provider, "apply_cdn", _cdn_set)
    monkeypatch.setattr(dns_provider, "audit_cdn", _cdn_audit)

    assert asyncio.run(cli.run_dns_records(apply=True)) == 2
    assert "No Cloudflare token" in capsys.readouterr().out

    token_file.write_text("secret-token")
    assert asyncio.run(cli.run_dns_records(apply=True)) == 0
    out = capsys.readouterr().out.splitlines()
    assert "A  nl.vpn.example.org: created" in out
    assert audited == [{"n": 1, "admin_id": None}]


def test_each_change_is_audited_against_its_server() -> None:
    from contextlib import asynccontextmanager
    from uuid import uuid4

    from nebula_api.dns_records import ServerAddress

    de, admin = uuid4(), uuid4()
    session = MagicMock()
    session.commit = AsyncMock()

    @asynccontextmanager
    async def sessions():  # type: ignore[no-untyped-def]
        yield session

    applied = [
        dns_provider.Applied(PANEL, "created", "created"),
        dns_provider.Applied(CDN, None, "refused"),  # nothing changed
        dns_provider.Applied(TUNNEL, "updated", "updated"),  # "nl" is not known
    ]
    known = [ServerAddress("de-1", "198.51.100.7", "172.30.101.1", de)]
    for admin_id, kind in ((admin, "admin"), (None, "system")):
        session.add.reset_mock()
        asyncio.run(dns_provider.audit(sessions, applied, known, admin_id=admin_id))  # type: ignore[arg-type]
        (entry,) = [call.args[0] for call in session.add.call_args_list]
        assert (entry.actor_kind, entry.actor_id, entry.target_id, entry.reason_code) == (
            kind,
            admin_id,
            de,
            "dns_record_created",
        )
