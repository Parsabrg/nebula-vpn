"""Protocol changes from the admin panel: the request for root, and its result."""

import json
from collections.abc import Iterator
from pathlib import Path, PurePosixPath

import pytest
from fastapi.testclient import TestClient
from test_configure_wrapper import wrapper

from nebula_agent.api import v1_protocols
from nebula_agent.api.v1_protocols import ProtocolsRequest, problem, read_job
from nebula_agent.drivers.fake import FakeXrayRunner
from nebula_agent.ledger import OperationLedger
from nebula_agent.main import create_app
from nebula_agent.settings import Settings

JOB = "0" * 32


def _settings(folder: Path) -> Settings:
    return Settings(
        env="test",
        configure_dir=PurePosixPath(str(folder)),
        xray_grpc_enabled=True,
        xray_tls_cert_file=PurePosixPath("/etc/cert.pem"),
        xray_tls_key_file=PurePosixPath("/etc/key.pem"),
        xray_hysteria_hop_ports="20000-50000",
    )


@pytest.fixture
def folder(tmp_path: Path) -> Path:
    return tmp_path / "configure"


@pytest.fixture
def client(tmp_path: Path, folder: Path, monkeypatch: pytest.MonkeyPatch) -> Iterator[TestClient]:
    monkeypatch.setattr(
        v1_protocols, "listening_ports", lambda kind="": [22, 8447] if kind == "tcp" else []
    )
    ledger = OperationLedger(PurePosixPath(str(tmp_path / "ledger.jsonl")), 100)
    app = create_app(_settings(folder), xray_driver=FakeXrayRunner(), ledger=ledger)
    with TestClient(app) as test_client:
        yield test_client


def test_a_change_becomes_a_request_and_its_result_is_acknowledged(
    client: TestClient, folder: Path
) -> None:
    now = client.post("/v1/protocols/state").json()
    assert {"name": "grpc", "enabled": True, "port": 8447} in now["protocols"]
    assert now["hop"] == "20000-50000" and now["job"] is None

    # gRPC stays where it listens (its own port is not "in use").
    body = {"protocols": {"grpc": 8447, "vmess": 8454}, "wg_port": 51820, "hop": ""}
    answer = client.post("/v1/protocols", json=body)
    assert answer.status_code == 202
    job = answer.json()["job"]
    written = json.loads((folder / "request.json").read_text(encoding="utf-8"))
    assert written == {"job": job, **body}
    assert client.post("/v1/protocols/state").json()["job"] == {
        "job": job, "state": "pending", "reason": None, "enabled": [], "disabled": [],
    }  # fmt: skip
    assert client.post("/v1/protocols", json=body).status_code == 409

    # Root took it and finished.
    (folder / "request.json").unlink()
    (folder / "result.json").write_text(
        json.dumps(
            {"job": job, "state": "done", "started_at": 1, "enabled": ["vmess-raw"], "disabled": []}
        ),
        encoding="utf-8",
    )
    assert client.post("/v1/protocols/state").json()["job"]["enabled"] == ["vmess-raw"]
    assert client.post("/v1/protocols/ack", json={"job": JOB}).status_code == 204
    assert (folder / "result.json").exists()  # another job's ack changes nothing
    assert client.post("/v1/protocols/ack", json={"job": job}).status_code == 204
    assert not (folder / "result.json").exists()
    assert json.loads((folder / "acked.json").read_text())["job"] == job
    assert client.post("/v1/protocols/state").json()["job"] is None


@pytest.mark.parametrize(
    ("protocols", "wg_port", "hop", "reason"),
    [
        ({"grpc": 8447, "ws": 8447}, 51820, "", "two protocols on one port"),
        ({"vmess": 8454, "ws": 8455}, 51820, "", "two protocols on one port"),
        ({"ss2022": 51820}, 51820, "", "two protocols on one port"),
        ({"hysteria": 443}, 51820, "", None),  # UDP 443 beside nginx
        ({"grpc": 443}, 51820, "", "TCP 443 is nginx's"),
        ({"grpc": 22}, 51820, "", "port 22 is kept for the server itself"),
        ({"tcp": 3000}, 51820, "", "TCP port 3000 is in use on this server"),
        ({"reality": 65535}, 51820, "", "reality: 65535 is not a port it can use"),
        ({"hysteria": 8450}, 30000, "20000-50000", "UDP port 30000 is inside the hop range"),
        ({}, 51820, "5000-4000", "the hop range is not low-high within 1024-65535"),
    ],
)
def test_problems(
    tmp_path: Path, protocols: dict[str, int], wg_port: int, hop: str, reason: str | None
) -> None:
    payload = ProtocolsRequest(protocols=protocols, wg_port=wg_port, hop=hop)
    assert problem(payload, _settings(tmp_path), {22, 3000, 8445, 8447}, {51820}) == reason


def test_refused_changes_say_why(client: TestClient, folder: Path) -> None:
    answer = client.post(
        "/v1/protocols", json={"protocols": {"grpc": 22}, "wg_port": 51820, "hop": ""}
    )
    assert answer.status_code == 422
    assert answer.json()["detail"] == "port 22 is kept for the server itself"
    bad = client.post("/v1/protocols", json={"protocols": {"x": 1}, "wg_port": 51820, "hop": ""})
    assert bad.status_code == 422
    assert not (folder / "request.json").exists()


def test_a_run_that_never_finished_reads_as_failed(folder: Path) -> None:
    folder.mkdir()
    (folder / "result.json").write_text(
        json.dumps({"job": JOB, "state": "running", "started_at": 1000}), encoding="utf-8"
    )
    assert read_job(folder, 1500).state == "running"  # type: ignore[union-attr]
    stale = read_job(folder, 1000 + 2401)
    assert (
        stale is not None
        and stale.state == "failed"
        and stale.reason == "the change did not finish"
    )
    (folder / "result.json").write_text("{", encoding="utf-8")
    assert read_job(folder, 0) is None


def test_the_tls_key_exchange_setting_goes_into_the_request(
    client: TestClient, folder: Path
) -> None:
    body = {"protocols": {"grpc": 8447}, "wg_port": 51820, "hop": "", "tls_pq": "off", "bbr": "off"}
    assert client.post("/v1/protocols", json=body).status_code == 202
    written = json.loads((folder / "request.json").read_text(encoding="utf-8"))
    assert written["tls_pq"] == "off"
    assert written["bbr"] == "off"


def test_the_tls_key_exchange_is_read_from_nginx_s_file(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, client: TestClient
) -> None:
    groups = tmp_path / "nebula-tls-groups.conf"
    assert v1_protocols.tls_key_exchange(groups) == (None, False)
    groups.write_text(
        "# NEBULA_TLS_PQ=auto (install.sh).\nssl_ecdh_curve X25519MLKEM768:X25519:prime256v1;\n",
        encoding="utf-8",
    )
    assert v1_protocols.tls_key_exchange(groups) == ("auto", True)
    groups.write_text(
        "# NEBULA_TLS_PQ=auto (install.sh).\nssl_ecdh_curve X25519:prime256v1;\n", encoding="utf-8"
    )
    assert v1_protocols.tls_key_exchange(groups) == ("auto", False)

    monkeypatch.setattr(v1_protocols, "TLS_GROUPS_FILE", groups)
    state = client.post("/v1/protocols/state").json()
    assert (state["tls_pq"], state["tls_pq_active"]) == ("auto", False)


def test_the_state_says_whether_bbr_is_set_and_in_use(tmp_path: Path) -> None:
    setting, kernel = tmp_path / "98-nebula-bbr.conf", tmp_path / "congestion"
    kernel.write_text("cubic\n", encoding="utf-8")
    assert v1_protocols.congestion_control(setting, kernel) == (None, False)
    setting.write_text("# NEBULA_BBR=on (install.sh).\n", encoding="utf-8")
    assert v1_protocols.congestion_control(setting, kernel) == ("on", False)
    kernel.write_text("bbr\n", encoding="utf-8")
    assert v1_protocols.congestion_control(setting, kernel) == ("on", True)


def test_a_joined_server_s_upstreams_become_a_request(
    client: TestClient, folder: Path, tmp_path: Path
) -> None:
    # No dns.env: the first server, whose resolver is the control plane's.
    assert client.post("/v1/protocols/state").json()["dns_upstreams"] is None
    one = {"upstreams": ["tcp://1.1.1.1:53"]}
    assert client.post("/v1/protocols/dns", json=one).status_code == 409

    dns_env = tmp_path / "dns.env"
    dns_env.write_text(
        "NEBULA_DNS_UPSTREAMS=-u https://1.1.1.1/dns-query -u tcp://8.8.8.8:53\nNEBULA_DNS_WG=\n",
        encoding="utf-8",
    )
    client.app.state.settings = _settings(folder).model_copy(  # type: ignore[attr-defined]
        update={"dns_env_file": PurePosixPath(str(dns_env))}
    )
    assert client.post("/v1/protocols/state").json()["dns_upstreams"] == [
        "https://1.1.1.1/dns-query",
        "tcp://8.8.8.8:53",
    ]
    for bad in (["dns.google"], ["tcp://1.1.1.1:53 --listen=0.0.0.0"], ["https://1.1.1.1"]):
        assert client.post("/v1/protocols/dns", json={"upstreams": bad}).status_code == 422
    answer = client.post("/v1/protocols/dns", json={"upstreams": ["tcp://9.9.9.9:53"]})
    assert answer.status_code == 202
    written = json.loads((folder / "request.json").read_text(encoding="utf-8"))
    assert written == {"job": answer.json()["job"], "dns": ["tcp://9.9.9.9:53"]}
    again = {"upstreams": ["tcp://9.9.9.9:53"]}
    assert client.post("/v1/protocols/dns", json=again).status_code == 409


@pytest.mark.parametrize(
    ("upstream", "fine"),
    [
        ("https://1.1.1.1/dns-query", True),
        ("h3://[2606:4700::1111]/dns-query", True),
        ("tls://9.9.9.9", True),
        ("tcp://1.1.1.1:53", True),
        ("8.8.8.8", True),
        ("https://dns.google/dns-query", False),
        ("tcp://1.1.1.1:53/x", False),
        ("tcp://2606:4700::1111", False),
        ("tcp://999.1.1.1", False),
        ("tcp://1.1.1.1:70000", False),
        ("sdns://AgcAAAAAAAAABzEuMC4wLjE", False),
    ],
)
def test_upstreams_go_by_address(upstream: str, fine: bool) -> None:
    assert (v1_protocols.upstream_problem(upstream) is None) is fine
    assert (wrapper.upstream_problem(upstream) is None) is fine


def test_upstreams_read_from_dns_env(tmp_path: Path) -> None:
    dns_env = tmp_path / "dns.env"
    dns_env.write_text("NEBULA_DNS_WG=\n", encoding="utf-8")
    assert v1_protocols.upstreams(dns_env) == []
    assert v1_protocols.upstreams(tmp_path / "missing") is None


def test_an_upstream_listed_twice_is_refused(client: TestClient, tmp_path: Path) -> None:
    dns_env = tmp_path / "dns.env"
    dns_env.write_text("NEBULA_DNS_UPSTREAMS=-u tcp://1.1.1.1:53\n", encoding="utf-8")
    client.app.state.settings = client.app.state.settings.model_copy(  # type: ignore[attr-defined]
        update={"dns_env_file": PurePosixPath(str(dns_env))}
    )
    twice = {"upstreams": ["tcp://1.1.1.1:53", "tcp://1.1.1.1:53"]}
    answer = client.post("/v1/protocols/dns", json=twice)
    assert answer.status_code == 422
    assert answer.json()["detail"] == "an upstream is listed twice"


def test_the_admin_allowlist_becomes_a_request(
    client: TestClient, folder: Path, tmp_path: Path
) -> None:
    # A joined server: no panel.
    assert client.post("/v1/protocols/state").json()["admin_allow"] is None
    some = {"allow": "203.0.113.7"}
    assert client.post("/v1/protocols/admin-allow", json=some).status_code == 409

    snippet = tmp_path / "allow.conf"
    snippet.write_text(
        "# From NEBULA_ADMIN_ALLOW=203.0.113.7,198.51.100.0/24 (install.sh).\n"
        "allow 203.0.113.7/32;\nallow 198.51.100.0/24;\ndeny all;\n",
        encoding="utf-8",
    )
    client.app.state.settings = client.app.state.settings.model_copy(  # type: ignore[attr-defined]
        update={"admin_allow_file": PurePosixPath(str(snippet))}
    )
    state = client.post("/v1/protocols/state").json()
    assert state["admin_allow"] == "203.0.113.7,198.51.100.0/24"
    for bad in ("", "example.com", "1.2.3.4; allow all", ",".join(["10.0.0.1"] * 33)):
        assert client.post("/v1/protocols/admin-allow", json={"allow": bad}).status_code == 422
    answer = client.post("/v1/protocols/admin-allow", json={"allow": " 203.0.113.7, 10.1.2.3/16"})
    assert answer.status_code == 202
    written = json.loads((folder / "request.json").read_text(encoding="utf-8"))
    assert written == {"job": answer.json()["job"], "admin_allow": "203.0.113.7/32,10.1.0.0/16"}


def test_an_old_snippet_without_its_line_reads_as_any(tmp_path: Path) -> None:
    snippet = tmp_path / "allow.conf"
    snippet.write_text("\n", encoding="utf-8")
    assert v1_protocols.admin_allow(snippet) == "any"
    assert v1_protocols.allow_list("any") == "any"


def test_an_unreadable_snippet_is_still_a_panel(tmp_path: Path) -> None:
    # A folder where the file should be: there, but not readable as one.
    (tmp_path / "allow.conf").mkdir()
    assert v1_protocols.admin_allow(tmp_path / "allow.conf") == "any"
    assert v1_protocols.allow_list("10.0.0.1, nonsense") is None
    assert v1_protocols.allow_list(" , ") is None


def test_the_admin_email_becomes_a_request(client: TestClient, folder: Path) -> None:
    for bad in ("x", "a b@example.com", "a@example", "-q@example.com --x", "a@b.c\n"):
        assert client.post("/v1/protocols/admin-email", json={"email": bad}).status_code == 422
    answer = client.post("/v1/protocols/admin-email", json={"email": "ops+vpn@example.org"})
    assert answer.status_code == 202
    written = json.loads((folder / "request.json").read_text(encoding="utf-8"))
    assert written == {"job": answer.json()["job"], "admin_email": "ops+vpn@example.org"}
