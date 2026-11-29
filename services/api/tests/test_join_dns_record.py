"""A joining server's own DNS record, asked for with its join token."""

import asyncio
from pathlib import Path
from typing import Any
from uuid import UUID, uuid4

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from test_dns_provider import _fake

import nebula_api.enrollment.routes as routes
from nebula_api import dns_provider
from nebula_api.dns_records import Record
from nebula_api.enrollment.service import EnrollmentRejected, JoinTicket
from nebula_api.settings import Settings

SERVER = uuid4()
GOOD = "v1.good"


class FakeService:
    def __init__(self, ticket: JoinTicket | None, taken: bool = False) -> None:
        self.ticket = ticket
        self.taken = taken

    async def redeemable(self, presented: str) -> JoinTicket:
        if self.ticket is None or presented != GOOD:
            raise EnrollmentRejected()
        return self.ticket

    async def name_taken(self, name: str, *, except_server: UUID | None) -> bool:
        return self.taken


def _client(
    tmp_path: Path,
    service: FakeService,
    *,
    address: str = "203.0.113.9",
    token: bool = True,
) -> TestClient:
    path = tmp_path / "cloudflare_dns_token"
    path.write_text("secret-token" if token else "")
    app = FastAPI()
    app.state.settings = Settings(
        env="test",
        api_public_url="https://api.vpn.example.org",
        cloudflare_dns_token_file=path,
    )
    app.state.enrollment_service = service
    app.include_router(routes.router)
    return TestClient(app, client=(address, 50000))


def _ask(client: TestClient, name: str = "nl.vpn.example.org", sent: str = GOOD) -> Any:
    return client.post("/v1/nodes/dns-record", json={"token": sent, "name": name})


def test_a_new_server_gets_its_own_name_at_its_own_address(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    sent: list[tuple[list[Record], bool]] = []

    async def apply(_key: str, records: list[Record], *, create_only: bool) -> list[Any]:
        sent.append((records, create_only))
        return [dns_provider.Applied(records[0], "created", "created")]

    monkeypatch.setattr(dns_provider, "apply", apply)
    with _client(tmp_path, FakeService(JoinTicket("nl", None, None))) as client:
        response = _ask(client, "NL.vpn.example.org.")
    assert response.status_code == 200
    assert response.json() == {
        "name": "nl.vpn.example.org",
        "value": "203.0.113.9",
        "change": "created",
    }
    ((records, create_only),) = sent
    assert records == [Record("nl.vpn.example.org", "A", "203.0.113.9", "server")]
    assert create_only is True


@pytest.mark.parametrize(
    ("service", "kwargs", "ask", "status", "detail"),
    [
        (FakeService(JoinTicket("nl", None, None)), {"token": False}, {}, 409, "no_dns_provider"),
        (FakeService(None), {}, {}, 400, "Enrollment was not accepted"),
        (
            FakeService(JoinTicket("nl", None, None)),
            {},
            {"sent": "v1.bad"},
            400,
            "Enrollment was not accepted",
        ),
        # Only the token's own name, never the panel's or another server's.
        (
            FakeService(JoinTicket("nl", None, None)),
            {},
            {"name": "api.vpn.example.org"},
            400,
            "name_not_allowed",
        ),
        (
            FakeService(JoinTicket("nl", None, None)),
            {},
            {"name": "nl.evil.example"},
            400,
            "name_not_allowed",
        ),
        (
            FakeService(JoinTicket("nl", None, None)),
            {"address": "10.1.2.3"},
            {},
            400,
            "address_not_public",
        ),
        (FakeService(JoinTicket("nl", None, None), taken=True), {}, {}, 409, "name_in_use"),
    ],
)
def test_what_a_token_holder_cannot_do(
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
    service: FakeService,
    kwargs: dict[str, Any],
    ask: dict[str, str],
    status: int,
    detail: str,
) -> None:
    async def apply(*_a: object, **_k: object) -> list[Any]:
        raise AssertionError("nothing may be sent to Cloudflare")

    monkeypatch.setattr(dns_provider, "apply", apply)
    with _client(tmp_path, service, **kwargs) as client:
        response = _ask(client, **ask)
    assert (response.status_code, response.json()["detail"]) == (status, detail)


def test_a_new_server_never_repoints_a_name_and_a_rebuilt_one_may_move_its_own(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    fake = _fake(monkeypatch)
    fake.zones = {"vpn.example.org": "z"}
    fake.existing = {("nl.vpn.example.org", "A"): "r-nl"}
    with _client(tmp_path, FakeService(JoinTicket("nl", None, None))) as client:
        response = _ask(client)
    assert (response.status_code, response.json()["detail"]) == (
        409,
        "this name already points somewhere else",
    )
    assert not [c for c in fake.calls if c[0] in {"PUT", "POST"}]

    rebuilt = JoinTicket("netherlands", SERVER, "nl.vpn.example.org")
    with _client(tmp_path, FakeService(rebuilt)) as client:
        response = _ask(client)
    assert response.status_code == 200
    assert response.json()["change"] == "updated"


def test_a_record_already_in_place_changes_nothing(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _fake(monkeypatch)
    fake.zones = {"vpn.example.org": "z"}
    fake.existing = {("nl.vpn.example.org", "A"): "r-nl"}
    fake.content = {"r-nl": "203.0.113.9"}
    record = Record("nl.vpn.example.org", "A", "203.0.113.9", "server")
    (applied,) = asyncio.run(dns_provider.apply("secret-token", [record], create_only=True))
    assert (applied.change, applied.detail) == (None, "already in place")


def test_add_server_names_the_server_only_with_a_provider(tmp_path: Path) -> None:
    settings = Settings(env="test", api_public_url="https://api.vpn.example.org:8444")
    assert routes.join_name(settings, JoinTicket("Amsterdam-1", None, None)) == (
        "amsterdam-1.vpn.example.org"
    )
    assert (
        routes.join_name(settings, JoinTicket("x", SERVER, "old.example.net")) == "old.example.net"
    )
    # A rebuilt server known by address, or an API on a bare domain: no rule.
    assert (
        routes.join_name(settings, JoinTicket("x", SERVER, "198.51.100.4")) == "x.vpn.example.org"
    )
    bare = Settings(env="test", api_public_url="https://example.org")
    assert routes.join_name(bare, JoinTicket("x", None, None)) is None
