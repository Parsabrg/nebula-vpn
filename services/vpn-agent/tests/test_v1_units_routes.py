"""The failed-units route: what the control plane is told, and when it is not."""

from collections.abc import Iterator
from pathlib import Path, PurePosixPath

import pytest
from fastapi.testclient import TestClient

from nebula_agent.api import v1_units
from nebula_agent.drivers.fake import FakeXrayRunner
from nebula_agent.ledger import OperationLedger
from nebula_agent.main import create_app
from nebula_agent.settings import Settings

LISTING = """\
nebula-vpn-agent.service loaded failed failed Nebula VPN agent
nebula-alert@nebula-vpn-agent.service.service loaded failed failed Report that it failed
nebula-hysteria.service loaded failed failed Hysteria2
"""


@pytest.fixture
def client(tmp_path: Path) -> Iterator[TestClient]:
    settings = Settings(env="test")
    ledger = OperationLedger(PurePosixPath(str(tmp_path / "ledger.jsonl")), 100)
    app = create_app(settings, xray_driver=FakeXrayRunner(), ledger=ledger)
    with TestClient(app) as test_client:
        yield test_client


def test_failed_units_leave_out_the_alerts(
    client: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    async def listing() -> str:
        return LISTING

    monkeypatch.setattr(v1_units, "_list_failed", listing)

    response = client.post("/v1/units/failed", json={})

    assert response.status_code == 200
    assert response.json() == {"failed": ["nebula-hysteria.service", "nebula-vpn-agent.service"]}


def test_nothing_failed_is_an_empty_list(
    client: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    async def listing() -> str:
        return ""

    monkeypatch.setattr(v1_units, "_list_failed", listing)

    assert client.post("/v1/units/failed", json={}).json() == {"failed": []}


def test_systemctl_not_answering_is_unknown_not_healthy(
    client: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    async def broken() -> str:
        raise OSError("no systemctl")

    monkeypatch.setattr(v1_units, "_list_failed", broken)

    assert client.post("/v1/units/failed", json={}).status_code == 503
