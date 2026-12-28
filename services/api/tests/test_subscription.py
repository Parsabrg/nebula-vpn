import asyncio
import base64
import json
import time
from datetime import UTC, datetime
from typing import Any
from urllib.parse import parse_qs, urlsplit
from uuid import UUID

import pytest
from fastapi import FastAPI, Request
from fastapi.testclient import TestClient

from nebula_api import subscription
from nebula_api.account.service import AccountEntry
from nebula_api.auth.http import install_auth_http_safeguards
from nebula_api.auth.user_service import (
    AuthenticatedUser,
    AuthenticationRejected,
    DeviceLimitReached,
)
from nebula_api.devices.schemas import XrayClientResponse
from nebula_api.provisioning.service import ProvisioningRejected, RequestXrayClientResult
from nebula_api.servers.service import AvailableProfileEntry, AvailableServerEntry
from nebula_api.settings import Settings
from nebula_api.subscription import _routes, share_link

_ID = UUID("11111111-2222-3333-4444-555555555555")


def _credential(**fields: object) -> XrayClientResponse:
    base: dict[str, object] = {
        "client_id": _ID,
        "uuid": _ID,
        "server_address": "de.example.org",
        "port": 443,
        "sni": "de.example.org",
        "transport": "raw",
        "transport_security": "tls",
    }
    return XrayClientResponse.model_validate(base | fields)


def test_vless_reality_link() -> None:
    link = share_link(
        _credential(
            transport_security="reality",
            reality_public_key="PBK",
            reality_short_id="ab",
            flow="xtls-rprx-vision",
        ),
        "germany | VLESS REALITY",
    )
    assert link is not None
    parts = urlsplit(link)
    assert parts.scheme == "vless" and parts.username == str(_ID) and parts.port == 443
    query = {k: v[0] for k, v in parse_qs(parts.query).items()}
    assert query["security"] == "reality" and query["pbk"] == "PBK" and query["sid"] == "ab"
    assert query["type"] == "tcp" and query["flow"] == "xtls-rprx-vision"
    assert query["encryption"] == "none"
    assert parts.fragment == "germany%20%7C%20VLESS%20REALITY"


def test_websocket_and_grpc_carry_their_settings() -> None:
    ws = share_link(_credential(transport="websocket", path="/ws"), "x")
    assert ws is not None and "type=ws" in ws and "path=%2Fws" in ws and "host=de.example.org" in ws
    grpc = share_link(_credential(transport="grpc", service_name="svc"), "x")
    assert grpc is not None and "serviceName=svc" in grpc and "mode=gun" in grpc


def test_both_routes_to_a_server_are_listed() -> None:
    credential = _credential(
        server_address="cdn.example.org",
        sni="cdn.example.org",
        transport="xhttp",
        ech_config_list="cloudflare-ech.com+udp://1.1.1.1",
        direct={"server_address": "de.example.org", "port": 8445, "sni": "de.example.org"},
    )
    links = [urlsplit(share_link(c, name) or "") for c, name in _routes(credential, "x")]
    assert [link.hostname for link in links] == ["de.example.org", "cdn.example.org"]
    assert [link.port for link in links] == [8445, 443]
    assert [link.fragment for link in links] == ["x", "x%20%28CDN%29"]
    assert ["ech" in parse_qs(link.query) for link in links] == [False, True]
    assert parse_qs(links[0].query)["sni"] == ["de.example.org"]
    assert _routes(_credential(), "x") == [(_credential(), "x")]


def test_vmess_link_is_base64_json() -> None:
    link = share_link(
        _credential(protocol="vmess", transport="websocket", transport_security="none", path="/v"),
        "germany | VMess",
    )
    assert link is not None and link.startswith("vmess://")
    data = json.loads(base64.b64decode(link.removeprefix("vmess://")))
    assert data["id"] == str(_ID) and data["net"] == "ws" and data["path"] == "/v"
    assert data["tls"] == "" and data["ps"] == "germany | VMess"


def test_shadowsocks_and_hysteria() -> None:
    ss = share_link(
        _credential(protocol="shadowsocks", method="2022-blake3-aes-128-gcm", password="pw"),  # noqa: S106 - test fixture
        "ss",
    )
    assert ss is not None
    user = urlsplit(ss).username or ""
    assert base64.urlsafe_b64decode(user + "==").decode() == "2022-blake3-aes-128-gcm:pw"
    hy = share_link(
        _credential(transport="hysteria", obfs_password="ob", port_hop="20000-30000"),  # noqa: S106
        "hy",
    )
    assert hy is not None and hy.startswith(f"hysteria2://{_ID}:{_ID}@de.example.org:443/?")
    assert "obfs=salamander" in hy and "obfs-password=ob" in hy and "mport=20000-30000" in hy


def test_ipv6_host_is_bracketed() -> None:
    link = share_link(_credential(server_address="2a01:4f8::1"), "x")
    assert link is not None and "@[2a01:4f8::1]:443" in link


# The two routes, with stand-in services.

_USER = UUID("11111111-1111-4111-8111-111111111111")
_DEVICE = UUID("33333333-3333-4333-8333-333333333333")
_SECRET = "s" * 43


class _Auth:
    def __init__(self, error: Exception | None = None) -> None:
        self.error = error

    async def authenticate_access_token(self, _token: str) -> AuthenticatedUser:
        return AuthenticatedUser(user_id=_USER, session_id=_ID, device_id=_ID)

    async def new_subscription(self, **_: object) -> str:
        if self.error is not None:
            raise self.error
        return _SECRET

    async def subscription_for_password(self, *, password: str, **_: object) -> str:
        if self.error is not None or password != "right":  # noqa: S105
            raise self.error or AuthenticationRejected
        return _SECRET

    async def subscription_owner(self, secret: str) -> tuple[UUID, UUID] | None:
        return (_USER, _DEVICE) if secret == _SECRET else None


class _Accounts:
    def __init__(self, entry: AccountEntry | None) -> None:
        self.entry = entry

    async def get_account(self, _user_id: UUID) -> AccountEntry | None:
        return self.entry


class _Servers:
    async def list_available_servers(
        self, _user_id: UUID, *, include_maintenance: bool
    ) -> list[AvailableServerEntry]:
        def profile(code: str, protocol: str = "vless") -> AvailableProfileEntry:
            return AvailableProfileEntry(
                code=code,
                display_name=code,
                protocol_id=_ID,
                protocol_code=protocol,
                ad_block=False,
            )

        return [
            AvailableServerEntry(
                code="germany",
                display_name="germany",
                public_host="de.example.org",
                profiles=[
                    profile("vless-reality"),
                    profile("wg", "wireguard"),
                    profile("vless-enc-dns"),
                    profile("broken"),
                ],
            )
        ]


def _account(expires_at: datetime | None = None) -> AccountEntry:
    return AccountEntry(
        email="owner@example.org",
        username="parsa",
        state="active",
        device_limit=5,
        devices_in_use=2,
        expires_at=expires_at,
        used_bytes=300,
        lifetime_bytes=900,
        quota_bytes=1000,
        remaining_bytes=700,
    )


def _client(auth: _Auth | None = None, account: AccountEntry | None = None) -> TestClient:
    settings = Settings(env="test")
    app = FastAPI()
    app.state.settings = settings
    app.state.user_auth_service = auth or _Auth()
    app.state.account_service = _Accounts(account)
    app.state.server_discovery_service = _Servers()
    app.state.provisioning_service = _Builds()
    install_auth_http_safeguards(app, settings)
    app.include_router(subscription.router)
    return TestClient(app)


class _Builds:
    """Counts subscription builds; refuses past [allowed]."""

    def __init__(self, allowed: int = 99) -> None:
        self.allowed = allowed
        self.builds = 0

    async def require_subscription_build(self, _device_id: object) -> None:
        from nebula_api.provisioning.service import ProvisioningRateLimited

        self.builds += 1
        if self.builds > self.allowed:
            raise ProvisioningRateLimited(900)


def test_new_link_is_a_path() -> None:
    answer = _client().post("/v1/account/subscription", headers={"Authorization": "Bearer t"})
    assert answer.status_code == 200
    assert answer.json() == {"path": f"/v1/sub/{_SECRET}"}


def test_new_link_names_the_cdn_when_there_is_one() -> None:
    # Other apps fetch it from networks that block the server's own address.
    client = _client()
    client.app.state.settings = Settings(env="test", cdn_host="cdn.example.org")  # type: ignore[attr-defined]
    answer = client.post("/v1/account/subscription", headers={"Authorization": "Bearer t"})
    assert answer.json()["url"] == f"https://cdn.example.org/v1/sub/{_SECRET}"


@pytest.mark.parametrize(
    ("error", "code"), [(DeviceLimitReached(), 403), (AuthenticationRejected(), 403)]
)
def test_new_link_refusals(error: Exception, code: int) -> None:
    answer = _client(_Auth(error)).post(
        "/v1/account/subscription", headers={"Authorization": "Bearer t"}
    )
    assert answer.status_code == code


def test_unknown_link_and_gone_account_are_404() -> None:
    assert _client(account=_account()).get("/v1/sub/nope").status_code == 404
    assert _client(account=None).get(f"/v1/sub/{_SECRET}").status_code == 404


def test_link_lists_share_links_with_usage(monkeypatch: pytest.MonkeyPatch) -> None:
    asked: list[str] = []

    async def credential(_request: object, **kwargs: str) -> XrayClientResponse:
        asked.append(kwargs["protocol_profile_code"])
        if kwargs["protocol_profile_code"] == "broken":
            raise ProvisioningRejected()
        return _credential(transport_security="reality", reality_public_key="K")

    monkeypatch.setattr(subscription, "xray_client_for", credential)
    subscription._cache.clear()
    client = _client(account=_account(datetime(2027, 1, 1, tzinfo=UTC)))
    answer = client.get(f"/v1/sub/{_SECRET}")
    assert answer.status_code == 200
    links = base64.b64decode(answer.text).decode().splitlines()
    assert len(links) == 1 and links[0].startswith("vless://")
    # WireGuard and the DNS tunnel are not asked for at all.
    assert asked == ["vless-reality", "broken"]
    assert answer.headers["subscription-userinfo"] == (
        "upload=0; download=300; total=1000; expire=1798761600"
    )
    # One profile failed: not cached, so the next fetch asks again,
    # and answers with what it has.
    assert client.get(f"/v1/sub/{_SECRET}").text == answer.text
    assert asked == ["vless-reality", "broken", "vless-reality", "broken"]


def test_missing_service_is_503() -> None:
    app = FastAPI()
    app.include_router(subscription.router)
    assert TestClient(app).get(f"/v1/sub/{_SECRET}").status_code == 503


def test_unknown_protocol_has_no_link() -> None:
    assert share_link(_credential(protocol="wireguard"), "x") is None
    trojan = share_link(_credential(protocol="trojan", password="pw"), "x")  # noqa: S106
    assert trojan is not None and trojan.startswith("trojan://pw@") and "encryption" not in trojan


def test_new_link_names_the_iran_relay_server_while_it_is_up(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # From Iran the server's own address and the CDN are often blocked; the
    # relay server in Iran passes /v1/sub/ on to the control plane.
    from types import SimpleNamespace
    from uuid import uuid4

    relay = SimpleNamespace(code="de-via-thr", via="thr")

    async def relays(_request: object) -> list[object]:
        return [relay]

    async def up(_request: object, _relays: object) -> set[str]:
        return {"de-via-thr"}

    class Topology:
        chosen: str | None = None

        async def relay_context(self) -> tuple[dict[str, object], dict[str, object]]:
            return {"thr": (uuid4(), "Tehran", "thr.example.org")}, {}

        async def choice(self, _key: str) -> str | None:
            return self.chosen

    monkeypatch.setattr(subscription, "relay_list", relays)
    monkeypatch.setattr(subscription, "relays_up", up)
    client = _client()
    client.app.state.settings = Settings(env="test", cdn_host="cdn.example.org")  # type: ignore[attr-defined]
    client.app.state.topology_admin_service = Topology()  # type: ignore[attr-defined]
    answer = client.post("/v1/account/subscription", headers={"Authorization": "Bearer t"})
    assert answer.json()["url"] == f"https://thr.example.org:8445/v1/sub/{_SECRET}"

    async def down(_request: object, _relays: object) -> set[str]:
        return set()

    monkeypatch.setattr(subscription, "relays_up", down)
    answer = client.post("/v1/account/subscription", headers={"Authorization": "Bearer t"})
    assert answer.json()["url"] == f"https://cdn.example.org/v1/sub/{_SECRET}"

    # An address the administrator chose wins, if it is still on offer.
    topology = client.app.state.topology_admin_service  # type: ignore[attr-defined]
    topology.chosen = "thr.example.org:8445"
    answer = client.post("/v1/account/subscription", headers={"Authorization": "Bearer t"})
    assert answer.json()["url"] == f"https://thr.example.org:8445/v1/sub/{_SECRET}"
    topology.chosen = "evil.example.net"
    answer = client.post("/v1/account/subscription", headers={"Authorization": "Bearer t"})
    assert answer.json()["url"] == f"https://cdn.example.org/v1/sub/{_SECRET}"


def test_a_build_counts_once_and_its_protocols_not_again(monkeypatch: pytest.MonkeyPatch) -> None:
    seen: list[object] = []

    async def credential(_request: object, **kwargs: object) -> XrayClientResponse:
        seen.append(kwargs.get("rate_limited"))
        return _credential()

    monkeypatch.setattr(subscription, "xray_client_for", credential)
    subscription._cache.clear()
    client = _client(account=_account(datetime(2027, 1, 1, tzinfo=UTC)))
    builds = client.app.state.provisioning_service  # type: ignore[attr-defined]
    assert client.get(f"/v1/sub/{_SECRET}").status_code == 200
    assert builds.builds == 1
    assert seen and set(seen) == {False}

    # Over the limit with nothing cached: refused, not a short list.
    subscription._cache.clear()
    builds.allowed = 1
    assert client.get(f"/v1/sub/{_SECRET}").status_code == 429


class _TwoServers:
    async def list_available_servers(
        self, _user_id: UUID, *, include_maintenance: bool
    ) -> list[AvailableServerEntry]:
        def server(code: str) -> AvailableServerEntry:
            return AvailableServerEntry(
                code=code,
                display_name=code,
                public_host=f"{code}.example.org",
                profiles=[
                    AvailableProfileEntry(
                        code=profile,
                        display_name=profile,
                        protocol_id=_ID,
                        protocol_code="vless",
                        ad_block=False,
                    )
                    for profile in ("vless-reality", "vless-xhttp")
                ],
            )

        return [server("germany"), server("netherlands")]


class _Provisioning(_Builds):
    """Active credentials for the profiles in [active]; the rest are applied
    on the agent, which takes a moment each."""

    def __init__(self, active: set[str]) -> None:
        super().__init__()
        self.active = active
        self.applied: list[str] = []
        self.applying = 0
        self.most_at_once = 0

    def _result(self) -> RequestXrayClientResult:
        return RequestXrayClientResult(
            client_id=_ID,
            uuid=_ID,
            server_address="de.example.org",
            port=443,
            sni="de.example.org",
            transport="raw",
            transport_security="tls",
            path=None,
            service_name=None,
            obfs_password=None,
            ad_block=False,
        )

    async def active_xray_client(self, **kwargs: str) -> RequestXrayClientResult | None:
        return self._result() if kwargs["protocol_profile_code"] in self.active else None

    async def request_xray_client(self, **kwargs: object) -> RequestXrayClientResult:
        assert kwargs["rate_limited"] is False
        self.applied.append(f"{kwargs['server_code']}/{kwargs['protocol_profile_code']}")
        self.applying += 1
        self.most_at_once = max(self.most_at_once, self.applying)
        await asyncio.sleep(0.05)
        self.applying -= 1
        return self._result()

    async def dns_profile_for(self, **_: object) -> str:
        return "default"


def _client_with(provisioning: _Provisioning) -> TestClient:
    client = _client(account=_account())
    app = client.app
    app.state.server_discovery_service = _TwoServers()  # type: ignore[attr-defined]
    app.state.provisioning_service = provisioning  # type: ignore[attr-defined]
    subscription._cache.clear()
    return client


def test_active_credentials_are_listed_without_asking_any_agent() -> None:
    provisioning = _Provisioning(active={"vless-reality", "vless-xhttp"})
    answer = _client_with(provisioning).get(f"/v1/sub/{_SECRET}")
    assert answer.status_code == 200
    assert len(base64.b64decode(answer.text).decode().splitlines()) == 4
    assert provisioning.applied == []


def test_missing_credentials_are_applied_on_both_servers_at_once() -> None:
    provisioning = _Provisioning(active={"vless-reality"})
    answer = _client_with(provisioning).get(f"/v1/sub/{_SECRET}")
    assert len(base64.b64decode(answer.text).decode().splitlines()) == 4
    assert sorted(provisioning.applied) == ["germany/vless-xhttp", "netherlands/vless-xhttp"]
    assert provisioning.most_at_once == 2


def test_a_new_link_is_built_from_when_it_is_made() -> None:
    # A new link's first build applies every credential, which took over a
    # minute: past the 15 s v2rayNG waits. It starts when the link is made,
    # so the first fetch finds it done (or waits on it, not on a second one).
    provisioning = _Provisioning(active=set())
    client = _client_with(provisioning)
    with client:
        made = client.post("/v1/account/subscription", headers={"Authorization": "Bearer t"})
        assert made.status_code == 200
        for _ in range(100):
            if subscription._cache:
                break
            time.sleep(0.02)
        assert provisioning.builds == 1
        assert len(provisioning.applied) == 4
        answer = client.get(f"/v1/sub/{_SECRET}")
    assert len(base64.b64decode(answer.text).decode().splitlines()) == 4
    # Answered from that build: nothing applied or counted again.
    assert provisioning.builds == 1
    assert len(provisioning.applied) == 4


def test_fetches_at_once_share_one_build() -> None:
    provisioning = _Provisioning(active=set())
    client = _client_with(provisioning)
    request = Request({"type": "http", "app": client.app, "headers": [], "client": None})

    async def both() -> None:
        first = subscription._build(request, _USER, _DEVICE)
        assert subscription._build(request, _USER, _DEVICE) is first
        await first

    asyncio.run(both())
    assert provisioning.builds == 1
    assert subscription._builds == {}


class _SlowNetherlands(_Provisioning):
    async def request_xray_client(self, **kwargs: object) -> RequestXrayClientResult:
        if kwargs["server_code"] == "netherlands":
            await asyncio.sleep(0.6)
        return await super().request_xray_client(**kwargs)


def test_a_slow_first_build_answers_with_what_is_ready(monkeypatch: pytest.MonkeyPatch) -> None:
    # v2rayNG gives up after 15 s: what is ready by then, rather than nothing.
    monkeypatch.setattr(subscription, "_FIRST_ANSWER_SECONDS", 0.2)
    provisioning = _SlowNetherlands(active={"vless-reality"})
    client = _client_with(provisioning)
    with client:
        first = client.get(f"/v1/sub/{_SECRET}")
        assert first.status_code == 200
        ready = base64.b64decode(first.text).decode().splitlines()
        assert 1 <= len(ready) < 4
        # Not kept as the answer: the build carries on and is cached whole.
        for _ in range(100):
            if subscription._cache:
                break
            time.sleep(0.02)
        second = client.get(f"/v1/sub/{_SECRET}")
    assert len(base64.b64decode(second.text).decode().splitlines()) == 4
    assert provisioning.builds == 1
    assert subscription._partial == {}


def test_a_link_without_the_app() -> None:
    def ask(client: TestClient, password: str) -> Any:
        return client.post(
            "/v1/auth/subscription", json={"identifier": "owner@example.org", "password": password}
        )

    with _client(account=_account()) as client:
        made = ask(client, "right")
        refused = ask(client, "wrong")
    assert made.status_code == 200
    assert made.headers["cache-control"] == "no-store"
    # A whole address: the page has nothing to add its own to, nor a QR code.
    assert made.json()["url"].startswith("http")
    assert made.json()["url"].endswith(f"/v1/sub/{_SECRET}")
    assert made.json()["qr_svg"].startswith("<svg")
    assert refused.status_code == 401
    with _client(_Auth(DeviceLimitReached()), _account()) as client:
        assert ask(client, "right").json() == {"detail": "device_limit_reached"}
