import asyncio
from collections.abc import Iterable
from typing import cast
from uuid import UUID, uuid4

from nebula_api.db.engine import SessionFactory
from nebula_api.servers.service import ServerDiscoveryService


class MappingRows:
    def __init__(self, rows: Iterable[dict[str, object]]) -> None:
        self._rows = list(rows)

    def mappings(self) -> "MappingRows":
        return self

    def all(self) -> list[dict[str, object]]:
        return self._rows


class ScriptedSession:
    def __init__(self, rows: Iterable[dict[str, object]] = ()) -> None:
        self._rows = list(rows)

    async def __aenter__(self) -> "ScriptedSession":
        return self

    async def __aexit__(self, *_args: object) -> None:
        return None

    async def execute(self, _statement: object) -> MappingRows:
        return MappingRows(self._rows)


class ScriptedFactory:
    def __init__(self, session: ScriptedSession) -> None:
        self._session = session

    def __call__(self) -> ScriptedSession:
        return self._session


USER_ID = UUID("11111111-1111-4111-8111-111111111111")


def test_returns_empty_when_no_rows_match() -> None:
    service = ServerDiscoveryService(
        cast(SessionFactory, ScriptedFactory(ScriptedSession(rows=[])))
    )

    result = asyncio.run(service.list_available_servers(USER_ID))

    assert result == []


def test_groups_multiple_profiles_under_one_server() -> None:
    protocol_id = uuid4()
    rows: list[dict[str, object]] = [
        {
            "server_code": "ams-1",
            "server_display_name": "Amsterdam 1",
            "server_country": "NL",
            "server_state": "active",
            "public_host": "ams-1.example.test",
            "profile_code": "wireguard-default",
            "profile_display_name": "WireGuard default",
            "protocol_id": protocol_id,
            "protocol_code": "wireguard",
            "ad_block": False,
            "required_port": 8445,
            "requires_udp": False,
            "transport": None,
            "transport_security": None,
            "client_endpoint": None,
        },
        {
            "server_code": "ams-1",
            "server_display_name": "Amsterdam 1",
            "server_country": None,
            "server_state": "active",
            "public_host": "ams-1.example.test",
            "profile_code": "wireguard-fast",
            "profile_display_name": "WireGuard fast",
            "protocol_id": protocol_id,
            "protocol_code": "wireguard",
            "ad_block": False,
            "required_port": 8445,
            "requires_udp": False,
            "transport": None,
            "transport_security": None,
            "client_endpoint": None,
        },
    ]
    service = ServerDiscoveryService(
        cast(SessionFactory, ScriptedFactory(ScriptedSession(rows=rows)))
    )

    result = asyncio.run(service.list_available_servers(USER_ID))

    assert len(result) == 1
    assert result[0].code == "ams-1"
    assert result[0].country == "NL"
    assert [profile.code for profile in result[0].profiles] == [
        "wireguard-default",
        "wireguard-fast",
    ]
    assert [profile.protocol_code for profile in result[0].profiles] == ["wireguard", "wireguard"]


def test_preserves_multiple_distinct_servers_in_order() -> None:
    rows: list[dict[str, object]] = [
        {
            "server_code": "ams-1",
            "server_display_name": "Amsterdam 1",
            "server_country": None,
            "server_state": "active",
            "public_host": "ams-1.example.test",
            "profile_code": "wireguard-default",
            "profile_display_name": "WireGuard default",
            "protocol_id": uuid4(),
            "protocol_code": "wireguard",
            "ad_block": False,
            "required_port": 8445,
            "requires_udp": False,
            "transport": None,
            "transport_security": None,
            "client_endpoint": None,
        },
        {
            "server_code": "nyc-1",
            "server_display_name": "New York 1",
            "server_country": None,
            "server_state": "active",
            "public_host": "nyc-1.example.test",
            "profile_code": "wireguard-default",
            "profile_display_name": "WireGuard default",
            "protocol_id": uuid4(),
            "protocol_code": "wireguard",
            "ad_block": False,
            "required_port": 8445,
            "requires_udp": False,
            "transport": None,
            "transport_security": None,
            "client_endpoint": None,
        },
    ]
    service = ServerDiscoveryService(
        cast(SessionFactory, ScriptedFactory(ScriptedSession(rows=rows)))
    )

    result = asyncio.run(service.list_available_servers(USER_ID))

    assert [entry.code for entry in result] == ["ams-1", "nyc-1"]


def test_a_server_under_maintenance_is_flagged() -> None:
    row: dict[str, object] = {
        "server_code": "ams-1",
        "server_display_name": "Amsterdam 1",
        "server_country": None,
        "server_state": "maintenance",
        "public_host": "ams-1.example.test",
        "profile_code": "wireguard-default",
        "profile_display_name": "WireGuard default",
        "protocol_id": uuid4(),
        "protocol_code": "wireguard",
        "ad_block": False,
        "required_port": 8445,
        "requires_udp": False,
        "transport": None,
        "transport_security": None,
        "client_endpoint": None,
    }
    service = ServerDiscoveryService(
        cast(SessionFactory, ScriptedFactory(ScriptedSession(rows=[row])))
    )

    result = asyncio.run(service.list_available_servers(USER_ID, include_maintenance=True))

    assert result[0].maintenance is True


def test_a_profile_is_listed_where_the_server_serves_it() -> None:
    def row(
        code: str, transport: str, security: str | None, port: int, told: object
    ) -> dict[str, object]:
        return {
            "server_code": "ams-1",
            "server_display_name": "Amsterdam 1",
            "server_country": None,
            "server_state": "active",
            "public_host": "ams-1.example.test",
            "profile_code": code,
            "profile_display_name": code,
            "protocol_id": uuid4(),
            "protocol_code": "vless",
            "ad_block": False,
            "required_port": port,
            "requires_udp": False,
            "transport": transport,
            "transport_security": security,
            "client_endpoint": told,
        }

    rows = [
        # This server answers on 443 instead of the profile's usual port.
        row("vless-xhttp-tls", "xhttp", "tls", 8445, {"port": 443}),
        # Nobody has been given this one here yet.
        row("vless-ws-tls", "websocket", "tls", 8448, None),
        # A CDN carries neither, though both use a transport it knows.
        row("vless-reality-xhttp", "xhttp", "reality", 8457, {"port": 8457}),
        row("vmess-ws", "websocket", None, 8455, {"port": 8455}),
    ]
    service = ServerDiscoveryService(
        cast(SessionFactory, ScriptedFactory(ScriptedSession(rows=rows)))
    )

    (server,) = asyncio.run(service.list_available_servers(USER_ID))

    assert [(p.code, p.required_port, p.transport) for p in server.profiles] == [
        ("vless-xhttp-tls", 443, "xhttp"),
        ("vless-ws-tls", 8448, "websocket"),
        ("vless-reality-xhttp", 8457, None),
        ("vmess-ws", 8455, None),
    ]
