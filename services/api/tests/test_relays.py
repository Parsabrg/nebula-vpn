"""Relays: a server listed on its own that forwards to another (the exit).

The relay hands out the device's credential on the exit, at the relay's
address and port; it is offered only while its agent last reached the exit.
"""

import asyncio
import json
from dataclasses import replace
from typing import cast
from unittest.mock import AsyncMock, MagicMock
from uuid import uuid4

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from pydantic import ValidationError
from redis.asyncio import Redis
from test_devices_routes import (
    AUTH_HEADERS,
    DEVICE_ID,
    FakeProvisioningService,
    FakeUserAuthService,
)
from test_servers_routes import FakeServerDiscoveryService

from nebula_api.auth.http import install_auth_http_safeguards
from nebula_api.auth.user_service import UserAuthService
from nebula_api.devices.routes import router as devices_router
from nebula_api.dns_profiles import RESOLVER_UP_SECONDS, ResolverHealth
from nebula_api.provisioning.service import ProvisioningService, RequestXrayClientResult
from nebula_api.relays import (
    RELAY_UP_SECONDS,
    RelayHealth,
    parse_relays,
    with_relay_codes,
)
from nebula_api.relays import router as relay_report_router
from nebula_api.servers.routes import router as servers_router
from nebula_api.servers.service import (
    AvailableProfileEntry,
    AvailableServerEntry,
    ServerDiscoveryService,
)
from nebula_api.settings import Settings
from nebula_api.usage.poll import UsagePollSummary

RELAY = {
    "code": "de-via-thr",
    "display_name": "Germany via Tehran",
    "exit": "de-1",
    "via": "thr",
    "host": "198.51.100.7",
    "ports": {"vless-tcp-tls": 443, "hysteria2": 443},
}
RELAYS = json.dumps([RELAY])


class FakeRedis:
    def __init__(self) -> None:
        self.values: dict[str, tuple[str, int]] = {}

    async def mget(self, keys: list[str]) -> list[object]:
        return [self.values.get(key, (None,))[0] for key in keys]

    async def set(self, name: str, value: str, ex: int) -> object:
        self.values[name] = (value, ex)
        return True


class RecordingProvisioning(FakeProvisioningService):
    def __init__(self) -> None:
        super().__init__()
        self.server_codes: list[object] = []

    async def request_xray_client(self, **kwargs: object) -> RequestXrayClientResult:
        self.server_codes.append(kwargs["server_code"])
        return await super().request_xray_client(**kwargs)

    async def revoke_xray_client(self, **kwargs: object):  # type: ignore[no-untyped-def]
        self.server_codes.append(kwargs["server_code"])
        return await super().revoke_xray_client(**kwargs)


def _health(*, up: bool) -> RelayHealth:
    health = RelayHealth(FakeRedis())
    if up:
        asyncio.run(health.record(parse_relays(RELAYS), {"thr"}))
    return health


def _app(health: RelayHealth | None) -> FastAPI:
    settings = Settings(env="test", relays=RELAYS)
    app = FastAPI()
    app.state.settings = settings
    app.state.user_auth_service = cast(UserAuthService, FakeUserAuthService())
    app.state.relay_health = health
    install_auth_http_safeguards(app, settings)
    return app


def _profile(code: str, protocol: str, port: int | None = None) -> AvailableProfileEntry:
    return AvailableProfileEntry(
        code=code,
        display_name=code,
        protocol_id=uuid4(),
        protocol_code=protocol,
        ad_block=code.endswith("-adblock"),
        required_port=port,
        transport="tcp",
    )


def _servers(health: RelayHealth | None, *, include_maintenance: bool = False) -> list[dict]:  # type: ignore[type-arg]
    discovery = FakeServerDiscoveryService()
    discovery.entries = [
        AvailableServerEntry(
            code="de-1",
            display_name="Germany",
            public_host="de.example.test",
            profiles=[
                _profile("vless-tcp-tls", "vless", 8447),
                _profile("vless-tcp-tls-adblock", "vless", 8447),
                _profile("vless-ws-tls", "vless", 8448),
                _profile("wireguard-native", "wireguard", 51820),
            ],
        )
    ]
    app = _app(health)
    app.state.server_discovery_service = cast(ServerDiscoveryService, discovery)
    app.include_router(servers_router)
    with TestClient(app) as client:
        response = client.get(
            "/v1/servers/",
            params={"include_maintenance": include_maintenance},
            headers=AUTH_HEADERS,
        )
    assert response.status_code == 200
    return response.json()["items"]  # type: ignore[no-any-return]


def test_relay_is_listed_with_the_exits_forwarded_profiles_at_its_ports() -> None:
    items = _servers(_health(up=True))

    assert [item["code"] for item in items] == ["de-1", "de-via-thr"]
    relay = items[1]
    assert (relay["display_name"], relay["public_host"], relay["maintenance"]) == (
        "Germany via Tehran",
        "198.51.100.7",
        False,
    )
    # Only what is forwarded; the ad-block sibling shares its port.
    assert [(p["code"], p["required_port"]) for p in relay["profiles"]] == [
        ("vless-tcp-tls", 443),
        ("vless-tcp-tls-adblock", 443),
    ]


def test_relay_profiles_come_in_the_order_the_setting_gives() -> None:
    relay = {**RELAY, "ports": {"vless-ws-tls": 2083, "vless-tcp-tls": 2053}}
    discovery = FakeServerDiscoveryService()
    discovery.entries = [
        AvailableServerEntry(
            code="de-1",
            display_name="Germany",
            public_host="de.example.test",
            profiles=[
                _profile("vless-tcp-tls", "vless", 8447),
                _profile("vless-ws-tls", "vless", 8448),
                _profile("vless-ws-tls-adblock", "vless", 8448),
            ],
        )
    ]
    app = _app(_health(up=True))
    app.state.settings = Settings(env="test", relays=json.dumps([relay]))
    app.state.server_discovery_service = cast(ServerDiscoveryService, discovery)
    app.include_router(servers_router)
    with TestClient(app) as client:
        items = client.get("/v1/servers/", headers=AUTH_HEADERS).json()["items"]
    assert [p["code"] for p in items[1]["profiles"]] == [
        "vless-ws-tls",
        "vless-ws-tls-adblock",
        "vless-tcp-tls",
    ]


@pytest.mark.parametrize("health", [None, _health(up=False)])
def test_a_relay_not_known_to_reach_its_exit_is_shown_as_maintenance(
    health: RelayHealth | None,
) -> None:
    assert [item["code"] for item in _servers(health)] == ["de-1"]
    relay = _servers(health, include_maintenance=True)[1]
    assert relay["maintenance"] is True


def _devices(provisioning: RecordingProvisioning, health: RelayHealth | None) -> TestClient:
    app = _app(health)
    app.state.provisioning_service = cast(ProvisioningService, provisioning)
    app.include_router(devices_router)
    return TestClient(app)


def test_relay_hands_out_the_exits_credential_at_its_own_address() -> None:
    provisioning = RecordingProvisioning()
    provisioning.xray_request_result = replace(
        provisioning.xray_request_result, port_hop="20000-50000"
    )
    body = {"server_code": "de-via-thr", "protocol_profile_code": "vless-tcp-tls-adblock"}
    with _devices(provisioning, _health(up=True)) as client:
        response = client.post(
            f"/v1/devices/{DEVICE_ID}/xray-client", json=body, headers=AUTH_HEADERS
        )
        revoked = client.post(
            f"/v1/devices/{DEVICE_ID}/xray-client/revoke", json=body, headers=AUTH_HEADERS
        )

    assert response.status_code == 200
    got = response.json()
    assert (got["server_address"], got["port"], got["port_hop"]) == ("198.51.100.7", 443, None)
    # The app keeps a relay in Iran out of WARP.
    assert got["relayed"] is True
    # TLS still names the exit, whose certificate the app checks.
    assert got["sni"] == "vps1.example.com"
    # One credential: asked for and revoked on the exit itself.
    assert revoked.status_code == 204
    assert provisioning.server_codes == ["de-1", "de-1"]


def test_relay_refuses_what_it_does_not_forward_and_while_down() -> None:
    provisioning = RecordingProvisioning()
    with _devices(provisioning, _health(up=True)) as client:
        missing = client.post(
            f"/v1/devices/{DEVICE_ID}/xray-client",
            json={"server_code": "de-via-thr", "protocol_profile_code": "vless-ws-tls"},
            headers=AUTH_HEADERS,
        )
    with _devices(provisioning, _health(up=False)) as client:
        down = client.post(
            f"/v1/devices/{DEVICE_ID}/xray-client",
            json={"server_code": "de-via-thr", "protocol_profile_code": "vless-tcp-tls"},
            headers=AUTH_HEADERS,
        )

    assert (missing.status_code, down.status_code) == (404, 423)
    assert provisioning.server_codes == []


def test_health_follows_the_relays_own_check() -> None:
    redis = FakeRedis()
    health = RelayHealth(redis)
    relays = parse_relays(RELAYS)
    summary = UsagePollSummary(
        servers_polled=2,
        servers_failed=0,
        samples=0,
        credentials_active=0,
        sources_failed=[],
        relay_checked={"thr"},
    )

    asyncio.run(health.record(relays, summary.relay_checked))
    assert asyncio.run(health.up(relays)) == {"de-via-thr"}
    assert redis.values["nebula:relay-up:de-via-thr"][1] == RELAY_UP_SECONDS
    # A poll that did not reach the relay leaves the mark to expire: the
    # relay's own report may have come in since.
    asyncio.run(health.record(relays, set()))
    assert asyncio.run(health.up(relays)) == {"de-via-thr"}
    redis.values.clear()
    assert asyncio.run(health.up(relays)) == set()
    assert asyncio.run(health.up(())) == set()


def _report_app(redis: FakeRedis, token: str) -> FastAPI:
    app = FastAPI()
    app.state.settings = Settings(env="test", relays=RELAYS, relay_report_token=token)
    app.state.relay_health = RelayHealth(redis)
    app.include_router(relay_report_router)
    return app


def test_a_relay_reports_itself_up_with_the_token() -> None:
    redis = FakeRedis()
    with TestClient(_report_app(redis, "s3cret-token")) as client:
        ok = client.post(
            "/v1/relays/de-via-thr/up", headers={"Authorization": "Bearer s3cret-token"}
        )
        wrong = client.post("/v1/relays/de-via-thr/up", headers={"Authorization": "Bearer no"})
        unknown = client.post(
            "/v1/relays/nope/up", headers={"Authorization": "Bearer s3cret-token"}
        )
    assert (ok.status_code, wrong.status_code, unknown.status_code) == (204, 404, 404)
    assert redis.values["nebula:relay-up:de-via-thr"] == ("1", RELAY_UP_SECONDS)
    assert list(redis.values) == ["nebula:relay-up:de-via-thr"]


def test_a_panel_relay_gets_what_it_should_be_in_the_answer() -> None:
    # The control plane cannot always reach an agent inside Iran; the relay's
    # own check-in always comes out, so its answer carries the settings.
    from nebula_api.agent_client.models import RelayPortSpec, SetRelayRequest

    via = uuid4()

    class Catalog:
        async def relays(self) -> tuple[object, ...]:
            return ()

        async def via_of(self, code: str) -> object:
            return via if code == "de-via-thr" else None

    class Topology:
        async def relay_request(self, **kwargs: object) -> tuple[object, SetRelayRequest]:
            assert kwargs["via_server_id"] == via
            return object(), SetRelayRequest(
                target="203.0.113.4",
                ports=[
                    RelayPortSpec(here=443, proto="udp", there=8450),
                    RelayPortSpec(here=2083, proto="tcp", there=8448, target="198.51.100.7"),
                ],
                report_url=f"{kwargs['report_base']}/v1/relays/de-via-thr/up",
                report_token=str(kwargs["report_token"]),
            )

    app = _report_app(FakeRedis(), "s3cret-token")
    app.state.relay_catalog = Catalog()
    app.state.topology_admin_service = Topology()
    with TestClient(app) as client:
        answer = client.post(
            "/v1/relays/de-via-thr/up", headers={"Authorization": "Bearer s3cret-token"}
        )
    assert answer.status_code == 200
    assert answer.text.splitlines()[:2] == [
        "NEBULA_RELAY_TARGET=203.0.113.4",
        # A second exit on the same relay server names its address.
        "NEBULA_RELAY_PORTS=443/udp:8450 2083/tcp:198.51.100.7:8448",
    ]
    assert "NEBULA_RELAY_REPORT_TOKEN=s3cret-token" in answer.text


def test_no_token_configured_records_nothing() -> None:
    redis = FakeRedis()
    with TestClient(_report_app(redis, "")) as client:
        answer = client.post("/v1/relays/de-via-thr/up", headers={"Authorization": "Bearer "})
    assert answer.status_code == 404
    assert redis.values == {}


@pytest.mark.parametrize(
    "change",
    [
        {"code": "de-1"},
        {"ports": {"vless-tcp-tls": 0}},
        {"ports": {"vless-tcp-tls-adblock": 443}},
        {"ports": {}},
        {"host": "bad host"},
        {"extra": 1},
    ],
)
def test_bad_relay_settings_are_refused(change: dict[str, object]) -> None:
    with pytest.raises(ValidationError):
        Settings(env="test", relays=json.dumps([{**RELAY, **change}]))


def test_relay_codes_are_unique_and_empty_means_none() -> None:
    with pytest.raises(ValidationError, match="unique"):
        Settings(env="test", relays=json.dumps([RELAY, RELAY]))
    assert Settings(env="test").relay_list() == ()


def test_a_device_on_the_exit_also_holds_its_relays() -> None:
    # The app ends a tunnel whose server is missing from its device's codes;
    # without this, a relay tunnel dropped with "access ended".
    relays = parse_relays(RELAYS)
    assert with_relay_codes(["de-1", "thr"], relays) == ["de-1", "de-via-thr", "thr"]
    assert with_relay_codes(["thr"], relays) == ["thr"]


def test_resolver_health_marks_only_servers_that_answered() -> None:
    redis = FakeRedis()
    health = ResolverHealth(redis)
    asyncio.run(health.record({"de-1"}))
    assert asyncio.run(health.is_up("de-1")) is True
    assert asyncio.run(health.is_up("thr")) is False
    assert redis.values["nebula:resolver-up:de-1"][1] == RESOLVER_UP_SECONDS


def test_the_relay_needs_only_its_exit_in_the_list() -> None:
    # The via server ("thr") is not among the account's servers -- disabled
    # as an exit, it never is -- and the relay is listed all the same.
    items = _servers(_health(up=True))
    assert "thr" not in [item["code"] for item in items]
    assert "de-via-thr" in [item["code"] for item in items]


def test_relay_ports_never_overlap_what_is_taken_or_reserved() -> None:
    from nebula_api.relays import pick_relay_ports, relayed_profile

    taken = {2052, 2053, 2082, 443}
    given = pick_relay_ports(["a", "b", "c"], taken, ["2080-2090"])
    assert given == {"a": 2095, "b": 2096, "c": 8443}
    assert not set(given.values()) & taken
    assert len(set(given.values())) == len(given)
    # Past the Cloudflare ports: the plain range, still skipping what is taken.
    many = pick_relay_ports([str(i) for i in range(14)], {10000}, ["10002-10003"])
    assert list(many.values())[-3:] == [10001, 10004, 10005]
    assert [
        relayed_profile(c)
        for c in ("hysteria2", "hysteria2-adblock", "wireguard-native", "vless-enc-dns")
    ] == [
        True,
        False,
        False,
        False,
    ]
    # REALITY only through a relay it was turned on for.
    assert not relayed_profile("vless-reality-vision")
    assert not relayed_profile("vless-reality-xhttp")
    assert relayed_profile("vless-reality-vision", reality=True)
    assert not relayed_profile("vless-reality-vision-adblock", reality=True)


class _FakeRedis:
    def __init__(self) -> None:
        self.data: dict[str, str] = {}

    async def mget(self, keys: list[str]) -> list[object]:
        return [self.data.get(key) for key in keys]

    async def set(self, name: str, value: str, ex: int) -> object:
        self.data[name] = value
        return True


def test_server_ports_keep_what_each_server_reported() -> None:
    import asyncio

    from nebula_api.relays import ServerPorts

    ports = ServerPorts(_FakeRedis())
    asyncio.run(ports.record({"tehran": (frozenset({22, 443}), ("20000-50000",))}))
    assert asyncio.run(ports.taken("tehran")) == ({22, 443}, ("20000-50000",))
    assert asyncio.run(ports.taken("unknown")) is None


class _Route:
    def __init__(self, code: str, via: str, ports: dict[str, int], reality: bool = False) -> None:
        self.code = code
        self.reality = reality
        self.exit_server_id = f"exit-{code}"
        self.via_server_id = via
        self.ports = ports


class _Server:
    def __init__(self, code: str) -> None:
        self.code = code


class _FillSession:
    """Answers fill_relay_ports' queries in order."""

    def __init__(self, routes: list[_Route], offered: list[list[str]]) -> None:
        self.answers: list[list[object]] = [list(routes)]
        self.answers += [list[object](codes) for codes in offered]
        self.committed = False

    async def scalars(self, _statement: object) -> object:
        rows = self.answers.pop(0)

        class _Rows(list):  # type: ignore[type-arg]
            def all(self) -> list[object]:
                return list(self)

        return _Rows(rows)

    async def get(self, _model: object, key: str) -> _Server:
        return _Server(key)

    async def commit(self) -> None:
        self.committed = True


def test_relays_get_free_ports_for_what_their_exit_offers() -> None:
    import asyncio
    from collections.abc import AsyncIterator
    from contextlib import asynccontextmanager
    from typing import Any, cast

    from nebula_api.relays import ServerPorts, fill_relay_ports

    # Germany's relay has 2053 already; the Netherlands' is new. The relay
    # server listens on 2052 and hops on 2080-2090.
    # Only the Netherlands' carries REALITY.
    germany = _Route("de-via-tehran", "tehran", {"vless-tcp-tls": 2053})
    netherlands = _Route("nl-via-tehran", "tehran", {}, reality=True)
    session = _FillSession(
        [germany, netherlands],
        [
            ["vless-reality-vision", "vless-tcp-tls", "vless-tcp-tls-adblock", "wireguard-native"],
            ["hysteria2", "vless-enc-dns", "vless-reality-xhttp", "vless-ws-tls"],
        ],
    )

    @asynccontextmanager
    async def scope() -> AsyncIterator[Any]:
        yield session

    redis = _FakeRedis()
    ports = ServerPorts(redis)
    asyncio.run(ports.record({"tehran": (frozenset({2052}), ("2080-2090",))}))
    given = asyncio.run(fill_relay_ports(cast(Any, lambda: scope()), ports))
    assert netherlands.ports == {
        "hysteria2": 2095,
        "vless-reality-xhttp": 2096,
        "vless-ws-tls": 8443,
    }
    assert germany.ports == {"vless-tcp-tls": 2053}
    assert given == [
        "nl-via-tehran:hysteria2=2095",
        "nl-via-tehran:vless-reality-xhttp=2096",
        "nl-via-tehran:vless-ws-tls=8443",
    ]
    assert session.committed


def test_a_relay_server_that_has_not_reported_is_left_for_later() -> None:
    import asyncio
    from collections.abc import AsyncIterator
    from contextlib import asynccontextmanager
    from typing import Any, cast

    from nebula_api.relays import ServerPorts, fill_relay_ports

    route = _Route("nl-via-tehran", "tehran", {})
    session = _FillSession([route], [["hysteria2"]])

    @asynccontextmanager
    async def scope() -> AsyncIterator[Any]:
        yield session

    assert (
        asyncio.run(fill_relay_ports(cast(Any, lambda: scope()), ServerPorts(_FakeRedis()))) == []
    )
    assert route.ports == {}


def test_a_usage_pass_records_busy_ports_and_gives_relay_ports(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    import nebula_api.cli as cli_module

    session = AsyncMock()
    factory = MagicMock(
        return_value=MagicMock(
            __aenter__=AsyncMock(return_value=session), __aexit__=AsyncMock(return_value=None)
        )
    )
    summary = MagicMock(
        busy={"nl": ([443], [])}, relay_checked={}, resolver_checked={}, read={"nl"}
    )
    redis = AsyncMock()
    recorded: list[object] = []

    class Ports:
        def __init__(self, _redis: object) -> None:
            pass

        async def record(self, busy: object) -> None:
            recorded.append(busy)

    monkeypatch.setattr(cli_module, "create_session_factory", lambda _engine: factory)
    monkeypatch.setattr(cli_module, "UsageService", lambda *_, **_kw: MagicMock())
    monkeypatch.setattr(cli_module, "load_panel_relays", AsyncMock(return_value=()))
    monkeypatch.setattr(cli_module, "run_usage_poll", AsyncMock(return_value=summary))
    monkeypatch.setattr(Redis, "from_url", staticmethod(lambda _url: redis))
    monkeypatch.setattr(cli_module, "ServerPorts", Ports)
    monkeypatch.setattr(cli_module, "fill_relay_ports", AsyncMock(return_value=["thr 2053"]))
    monkeypatch.setattr(cli_module, "renew_traffic_quotas", AsyncMock(return_value=0))
    monkeypatch.setattr(cli_module, "enforce_traffic_quotas", AsyncMock())
    monkeypatch.setattr(cli_module, "enforce_access_expiry", AsyncMock())
    monkeypatch.setattr(cli_module, "credentials_awaiting_removal", AsyncMock(return_value=False))
    monkeypatch.setattr(cli_module, "remove_erased_accounts", AsyncMock(return_value=0))
    settings = MagicMock(xray_client_dns="")
    settings.relay_list.return_value = ()

    asyncio.run(cli_module._collect_usage_once(settings, MagicMock(), MagicMock()))

    assert recorded == [summary.busy]
    redis.set.assert_awaited_once_with("nebula:server-read:nl", "1", ex=120)
    assert "relay port given: thr 2053" in capsys.readouterr().out
    redis.aclose.assert_awaited_once_with()


def test_a_relay_forwards_shadowsocks_over_both_transports() -> None:
    from nebula_api.topology_admin.service import _transports

    # Shadowsocks-2022 carries UDP on its TCP port; without it UDP apps fail via the relay.
    assert _transports("shadowsocks-2022", False) == ("tcp", "udp")
    assert _transports("hysteria2", True) == ("udp",)
    assert _transports("vless-tcp-tls", False) == ("tcp",)


def test_a_relay_carries_its_exit_country_and_where_it_is_entered() -> None:
    discovery = FakeServerDiscoveryService()
    discovery.entries = [
        AvailableServerEntry(
            code="de-1",
            display_name="node-3",
            public_host="de.example.test",
            profiles=[_profile("vless-tcp-tls", "vless", 8447)],
            country="DE",
        )
    ]
    discovery.country_by_code = {"de-1": "DE", "thr": "IR"}
    app = _app(_health(up=True))
    app.state.settings = Settings(env="test", relays=RELAYS)
    app.state.server_discovery_service = cast(ServerDiscoveryService, discovery)
    app.include_router(servers_router)
    with TestClient(app) as client:
        items = client.get("/v1/servers/", headers=AUTH_HEADERS).json()["items"]
    assert [(i["code"], i["country"], i["via_country"]) for i in items] == [
        ("de-1", "DE", None),
        ("de-via-thr", "DE", "IR"),
    ]
