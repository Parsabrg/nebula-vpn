import json
import logging
import re

import pytest
from fastapi.testclient import TestClient

from nebula_api.main import create_app
from nebula_api.settings import Settings


async def ready_database() -> bool:
    return True


async def unavailable_database() -> bool:
    return False


def test_health_probe_is_non_sensitive() -> None:
    with TestClient(create_app(Settings(env="test"), readiness_check=ready_database)) as client:
        response = client.get("/healthz")

    assert response.status_code == 200
    assert response.json() == {"status": "ok", "service": "nebula-api", "version": "0.1.0"}


def test_readiness_is_enabled_during_lifespan() -> None:
    with TestClient(create_app(Settings(env="test"), readiness_check=ready_database)) as client:
        response = client.get("/readyz")

    assert response.status_code == 200
    assert response.json()["status"] == "ready"


def test_readiness_is_disabled_before_startup() -> None:
    client = TestClient(create_app(Settings(env="test"), readiness_check=ready_database))
    try:
        response = client.get("/readyz")
    finally:
        client.close()

    assert response.status_code == 503
    assert response.json()["status"] == "not_ready"


def test_documentation_and_openapi_are_not_public() -> None:
    with TestClient(create_app(Settings(env="test"), readiness_check=ready_database)) as client:
        assert client.get("/docs").status_code == 404
        assert client.get("/openapi.json").status_code == 404


def test_readiness_is_generic_when_database_is_unavailable() -> None:
    with TestClient(
        create_app(Settings(env="test"), readiness_check=unavailable_database)
    ) as client:
        response = client.get("/readyz")

    assert response.status_code == 503
    assert response.json() == {
        "status": "not_ready",
        "service": "nebula-api",
        "version": "0.1.0",
    }


def test_phase_1_3_registers_probes_and_separate_auth_realms() -> None:
    with TestClient(create_app(Settings(env="test"), readiness_check=ready_database)) as client:
        user = client.post(
            "/v1/auth/login",
            json={
                "identifier": "user@example.com",
                "password": "password-canary",
                "device_name": "Phone",
                "platform": "android",
                "client_version": "1.0",
            },
        )
        admin = client.post(
            "/v1/admin/auth/login",
            headers={"Origin": "http://localhost:3000"},
            json={"identifier": "owner@example.com", "password": "password-canary"},
        )

    assert user.status_code == admin.status_code == 503


def test_metrics_count_requests_by_route_template() -> None:
    with TestClient(create_app(Settings(env="test"), readiness_check=ready_database)) as client:
        client.get("/healthz")
        client.get("/no/such/path/route-canary")
        response = client.get("/metrics")

    assert response.status_code == 200
    assert response.headers["content-type"].startswith("text/plain")
    body = response.text
    assert 'nebula_api_requests_total{method="GET",route="/healthz",status="200"}' in body
    assert 'route="unmatched",status="404"' in body
    # A word, not digits: process metrics (memory, start time) can hold any
    # run of digits by chance, which failed CI once.
    assert "route-canary" not in body
    assert "nebula_api_request_seconds_bucket" in body


def test_each_request_is_logged_by_route_template_with_its_id(
    caplog: pytest.LogCaptureFixture,
) -> None:
    secret = "S" * 43
    application = create_app(Settings(env="test"))
    with caplog.at_level(logging.DEBUG, logger="nebula_api.access"):
        client = TestClient(application)
        answer = client.get(f"/v1/sub/{secret}", headers={"x-request-id": "a" * 32})
        client.get("/healthz", headers={"x-request-id": "bad id\nforged"})

    access = [record for record in caplog.records if record.name == "nebula_api.access"]
    lines = [json.loads(record.getMessage()) for record in access]
    assert answer.headers["x-request-id"] == "a" * 32
    assert lines[0]["route"] == "/v1/sub/{secret}"
    assert lines[0]["request_id"] == "a" * 32
    assert set(lines[0]) == {"method", "route", "status", "ms", "request_id"}
    assert secret not in caplog.text
    # A probe is logged at DEBUG, and a header that is not an id is replaced.
    assert access[1].levelno == logging.DEBUG
    assert re.fullmatch(r"[0-9a-f]{32}", lines[1]["request_id"])
