"""server-problems: what the first server's health check is told about the others."""

import asyncio

import httpx

from nebula_api import server_problems
from nebula_api.agent_client.client import AgentClient
from nebula_api.server_problems import Target
from nebula_api.settings import Settings


def _builder(answers: dict[str, httpx.Response | Exception]) -> server_problems.AgentBuilder:
    def build(agent_host: str, agent_port: int) -> AgentClient:
        async def handler(request: httpx.Request) -> httpx.Response:
            assert request.url.path == "/v1/units/failed"
            answer = answers[agent_host]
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


def test_each_problem_is_one_line_naming_its_server() -> None:
    found = [
        Target("germany", "172.30.101.1", 9443),
        Target("netherlands", "nl.example.org", 9443),
        Target("tehran", "ir.example.org", 9443),
    ]
    answers: dict[str, httpx.Response | Exception] = {
        "172.30.101.1": httpx.Response(200, json={"failed": []}),
        "nl.example.org": httpx.Response(
            200, json={"failed": ["nebula-hysteria.service", "nebula-xray.service"]}
        ),
        "ir.example.org": httpx.ConnectError("refused"),
    }

    lines = asyncio.run(server_problems.check(found, _builder(answers)))

    assert lines == [
        "netherlands: nebula-hysteria.service failed",
        "netherlands: nebula-xray.service failed",
        "tehran: unreachable (its agent does not answer)",
    ]


def test_an_agent_too_old_to_say_is_not_a_problem() -> None:
    found = [Target("tehran", "ir.example.org", 9443)]
    answers: dict[str, httpx.Response | Exception] = {
        "ir.example.org": httpx.Response(404, json={"detail": "Not Found"}),
    }

    assert asyncio.run(server_problems.check(found, _builder(answers))) == []


def test_an_agent_that_cannot_list_its_units_is_reported() -> None:
    found = [Target("tehran", "ir.example.org", 9443)]
    answers: dict[str, httpx.Response | Exception] = {
        "ir.example.org": httpx.Response(503, json={"detail": "units unknown"}),
    }

    assert asyncio.run(server_problems.check(found, _builder(answers))) == [
        "tehran: its agent cannot list its units"
    ]
