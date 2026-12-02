"""server-problems: what the first server's health check is told about the others."""

import asyncio
import json
from datetime import UTC, datetime

import httpx

from nebula_api import server_problems
from nebula_api.agent_client.client import AgentClient
from nebula_api.server_problems import Target
from nebula_api.settings import Settings

NOW = datetime(2026, 12, 2, 12, 0, tzinfo=UTC)
FRESH = "2026-12-02T11:50:00+00:00"
NONE_FOUND = httpx.Response(200, json={"checked_at": FRESH, "findings": []})
Answer = httpx.Response | Exception


def _builder(
    answers: dict[str, dict[str, Answer]], asked: list[tuple[str, object]] | None = None
) -> server_problems.AgentBuilder:
    def build(agent_host: str, agent_port: int) -> AgentClient:
        async def handler(request: httpx.Request) -> httpx.Response:
            if asked is not None:
                asked.append((request.url.path, json.loads(request.content or b"{}")))
            answer = answers[agent_host][request.url.path]
            if isinstance(answer, Exception):
                raise answer
            return answer

        return AgentClient(
            agent_host=agent_host,
            agent_port=agent_port,
            settings=Settings(),
            transport=httpx.MockTransport(handler),
        )

    return build


def _units(failed: list[str]) -> httpx.Response:
    return httpx.Response(200, json={"failed": failed})


def test_each_problem_is_one_line_naming_its_server() -> None:
    found = [
        Target("germany", "172.30.101.1", 9443),
        Target("netherlands", "198.51.100.8", 9443),
        Target("tehran", "198.51.100.9", 9443),
    ]
    answers: dict[str, dict[str, Answer]] = {
        "172.30.101.1": {"/v1/units/failed": _units([]), "/v1/security": NONE_FOUND},
        "198.51.100.8": {
            "/v1/units/failed": _units(["nebula-hysteria.service", "nebula-xray.service"]),
            "/v1/security": NONE_FOUND,
        },
        "198.51.100.9": {"/v1/units/failed": httpx.ConnectError("refused")},
    }

    lines = asyncio.run(server_problems.check(found, _builder(answers), now=NOW))

    assert lines == [
        "netherlands: nebula-hysteria.service failed",
        "netherlands: nebula-xray.service failed",
        "tehran: unreachable (its agent does not answer)",
    ]


def test_security_findings_are_reported_and_the_limit_handed_over() -> None:
    found = [
        Target("germany", "172.30.101.1", 9443),
        Target("tehran", "198.51.100.9", 9443),
        Target("named", "relay.example.org", 9443),
    ]
    finding = {
        "checked_at": FRESH,
        "findings": [{"summary": "traffic: 400 GB in a day", "detail": "d"}],
    }
    answers: dict[str, dict[str, Answer]] = {
        host: {"/v1/units/failed": _units([]), "/v1/security": httpx.Response(200, json=finding)}
        for host in ("172.30.101.1", "198.51.100.9", "relay.example.org")
    }
    asked: list[tuple[str, object]] = []

    lines = asyncio.run(server_problems.check(found, _builder(answers, asked), 50, NOW))

    # The control plane's own server mails its findings itself; a server
    # known by name is never taken for it.
    assert lines == ["tehran: traffic: 400 GB in a day", "named: traffic: 400 GB in a day"]
    assert ("/v1/security", {"traffic_gb_per_day": 50}) in asked
    assert all(body == {"traffic_gb_per_day": 50} for path, body in asked if path == "/v1/security")


def test_a_security_check_that_stopped_is_reported() -> None:
    found = [Target("tehran", "198.51.100.9", 9443)]
    old = {"checked_at": "2026-12-01T08:00:00+00:00", "findings": []}
    answers: dict[str, dict[str, Answer]] = {
        "198.51.100.9": {
            "/v1/units/failed": _units([]),
            "/v1/security": httpx.Response(200, json=old),
        }
    }
    assert asyncio.run(server_problems.check(found, _builder(answers), now=NOW)) == [
        "tehran: its security check has not run since 2026-12-01 08:00 UTC"
    ]


def test_an_agent_too_old_to_say_is_not_a_problem() -> None:
    found = [Target("tehran", "198.51.100.9", 9443)]
    old = httpx.Response(404, json={"detail": "Not Found"})
    answers: dict[str, dict[str, Answer]] = {
        "198.51.100.9": {"/v1/units/failed": old, "/v1/security": old},
    }

    assert asyncio.run(server_problems.check(found, _builder(answers), now=NOW)) == []


def test_an_agent_that_cannot_list_its_units_is_reported() -> None:
    found = [Target("tehran", "198.51.100.9", 9443)]
    answers: dict[str, dict[str, Answer]] = {
        "198.51.100.9": {
            "/v1/units/failed": httpx.Response(503, json={"detail": "units unknown"}),
        },
    }

    assert asyncio.run(server_problems.check(found, _builder(answers), now=NOW)) == [
        "tehran: its agent cannot list its units"
    ]
