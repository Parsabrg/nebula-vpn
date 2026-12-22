"""StormDNS and Soar beside CottenDNS, and the router on port 53."""

import json
from collections.abc import Iterator
from pathlib import Path, PurePosixPath

import pytest
from fastapi.testclient import TestClient
from test_cottendns import KEY, _client
from test_cottendns import _settings as _cotten_settings

import nebula_agent.drivers.cottendns as cottendns
from nebula_agent.drivers._exec import CompletedRun
from nebula_agent.settings import Settings

SOAR_KEY = "A" * 43 + "="  # gitleaks:allow (test value)


def _settings(tmp_path: Path, **overrides: object) -> Settings:
    values: dict[str, object] = {
        "cottendns_config_file": PurePosixPath(str(tmp_path / "cotten" / "server_config.toml")),
        "stormdns_config_file": PurePosixPath(str(tmp_path / "storm" / "server_config.toml")),
        "soar_env_file": PurePosixPath(str(tmp_path / "soar" / "server.env")),
        "dns_router_config_file": PurePosixPath(str(tmp_path / "router" / "config.json")),
        "dns_router_listen": "203.0.113.5:53",
    }
    values.update(overrides)
    for folder in ("cotten", "storm", "soar", "router"):
        (tmp_path / folder).mkdir(exist_ok=True)
    return _cotten_settings(tmp_path, **values)


@pytest.fixture
def systemctl(monkeypatch: pytest.MonkeyPatch) -> list[list[str]]:
    calls: list[list[str]] = []
    running: set[str] = set()

    async def fake_run(argv: list[str], *, timeout_seconds: float) -> CompletedRun:
        del timeout_seconds
        _, verb, unit = argv
        if verb == "is-active":
            return CompletedRun(0 if unit in running else 3, b"", b"")
        calls.append(argv)
        (running.add if verb == "restart" else running.discard)(unit)
        return CompletedRun(returncode=0, stdout=b"", stderr=b"")

    monkeypatch.setattr(cottendns, "run_fixed_argv", fake_run)
    return calls


@pytest.fixture
def client(tmp_path: Path) -> Iterator[TestClient]:
    yield from _client(_settings(tmp_path), tmp_path)


BODY = {
    "domains": ["t1.example.org"],
    "key": KEY,
    "engines": [
        {"engine": "stormdns", "domains": ["s1.example.org"], "key": KEY},
        {"engine": "soar", "domains": ["r1.example.org"], "key": SOAR_KEY},
    ],
}


def test_every_engine_forwards_only_to_vless_encryption(
    client: TestClient, tmp_path: Path, systemctl: list[list[str]]
) -> None:
    assert client.post("/v1/dns-tunnel", json=BODY).status_code == 204

    storm = (tmp_path / "storm" / "server_config.toml").read_text()
    assert 'PROTOCOL_TYPE = "TCP"' in storm and "FORWARD_PORT = 8453" in storm
    assert 'UDP_HOST = "127.0.0.1"' in storm and "UDP_PORT = 5311" in storm
    assert (tmp_path / "storm" / "key").read_text() == KEY + "\n"

    soar = (tmp_path / "soar" / "server.env").read_text().splitlines()
    assert "SOAR_ZONE=r1.example.org" in soar
    assert "SOAR_LISTEN=127.0.0.1:5312" in soar
    assert "SOAR_TARGET=127.0.0.1:8453" in soar
    assert (tmp_path / "soar" / "key").read_text() == SOAR_KEY + "\n"

    router = json.loads((tmp_path / "router" / "config.json").read_text())
    assert router["listen_udp"] == "203.0.113.5:53"
    assert router["unmatched_action"] == "drop"
    assert [(r["domains"], r["backend"], r["tcp_backend"]) for r in router["routes"]] == [
        (["t1.example.org"], "127.0.0.1:5310", "127.0.0.1:5310"),
        (["s1.example.org"], "127.0.0.1:5311", "disabled"),
        (["r1.example.org"], "127.0.0.1:5312", "disabled"),
    ]
    units = [argv[2] for argv in systemctl if argv[1] == "restart"]
    assert units == [
        "nebula-cottendns.service",
        "nebula-stormdns.service",
        "nebula-soar.service",
        "nebula-dnsrouter.service",
    ]

    # The same again changes nothing; dropping Soar stops it and reroutes.
    systemctl.clear()
    assert client.post("/v1/dns-tunnel", json=BODY).status_code == 204
    assert systemctl == []
    body = {**BODY, "engines": BODY["engines"][:1]}
    assert client.post("/v1/dns-tunnel", json=body).status_code == 204
    assert not (tmp_path / "soar" / "server.env").exists()
    assert not (tmp_path / "soar" / "key").exists()
    assert [argv[1:] for argv in systemctl] == [
        ["stop", "nebula-soar.service"],
        ["restart", "nebula-dnsrouter.service"],
    ]


def test_no_router_where_another_program_owns_port_53(
    tmp_path: Path, systemctl: list[list[str]]
) -> None:
    for client in _client(_settings(tmp_path, dns_router_listen=""), tmp_path):
        assert client.post("/v1/dns-tunnel", json=BODY).status_code == 204
    assert not (tmp_path / "router" / "config.json").exists()
    assert "nebula-dnsrouter.service" not in [argv[2] for argv in systemctl]


@pytest.mark.parametrize(
    "engines",
    [
        [{"engine": "soar", "domains": ["r1.example.org"], "key": KEY}],  # a hex key
        [{"engine": "stormdns", "domains": ["s1.example.org"], "key": SOAR_KEY}],
        [{"engine": "masterdns", "domains": ["m1.example.org"], "key": KEY}],
        [{"engine": "stormdns", "domains": ["s1.example.org"], "key": KEY}] * 2,
    ],
)
def test_bad_engines_change_nothing(
    client: TestClient, tmp_path: Path, systemctl: list[list[str]], engines: object
) -> None:
    response = client.post("/v1/dns-tunnel", json={**BODY, "engines": engines})
    assert response.status_code == 422
    assert systemctl == []
    assert not (tmp_path / "router" / "config.json").exists()
