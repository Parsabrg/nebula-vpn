"""Prometheus metrics and the access log for the API.

Metrics are read on the host at 127.0.0.1:8000/metrics; nginx answers
/metrics from outside with 404.

Both name a request by its route template (`/v1/sub/{secret}`), never the raw
path or query, so a secret in a path never reaches a label or a log line and a
scanner cannot grow the label set. The access log has one JSON line per
request: method, route, status, duration and request id. No bodies, headers,
client addresses or accounts: this service is used to get around censorship.
uvicorn's own access log stays off (Dockerfile), since it prints raw paths.
"""

import json
import logging
import re
import sys
import time
from uuid import uuid4

from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest
from starlette.types import ASGIApp, Message, Receive, Scope, Send

REQUESTS = Counter(
    "nebula_api_requests_total", "HTTP requests answered", ["method", "route", "status"]
)
LATENCY = Histogram("nebula_api_request_seconds", "Time to answer an HTTP request", ["route"])


ACCESS_LOG = logging.getLogger("nebula_api.access")
_PROBES = frozenset({"/healthz", "/readyz", "/metrics"})
# nginx's $request_id is 32 hex digits; anything else is replaced, so a
# caller cannot write into the log through the header.
_REQUEST_ID = re.compile(r"[A-Za-z0-9-]{8,64}")


def configure_logging(level: str) -> None:
    """Send the API's own logs (`nebula_api.*`) to stderr at [level].

    NEBULA_LOG_LEVEL was read and never applied, so nothing below WARNING
    was written. Idempotent: tests build many apps in one process.
    """

    logger = logging.getLogger("nebula_api")
    logger.setLevel(level)
    if not any(getattr(handler, "_nebula", False) for handler in logger.handlers):
        handler = logging.StreamHandler(sys.stderr)
        handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(name)s %(message)s"))
        handler._nebula = True  # type: ignore[attr-defined]
        logger.addHandler(handler)


def _request_id(scope: Scope) -> str:
    for name, value in scope.get("headers", ()):
        if name == b"x-request-id":
            candidate: str = value.decode("latin-1")
            if _REQUEST_ID.fullmatch(candidate):
                return candidate
    return uuid4().hex


class MetricsMiddleware:
    def __init__(self, app: ASGIApp) -> None:
        self.app = app

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        started, status = time.perf_counter(), 500
        request_id = _request_id(scope)

        async def capture(message: Message) -> None:
            nonlocal status
            if message["type"] == "http.response.start":
                status = message["status"]
                message["headers"] = [
                    *message.get("headers", []),
                    (b"x-request-id", request_id.encode()),
                ]
            await send(message)

        try:
            await self.app(scope, receive, capture)
        finally:
            seconds = time.perf_counter() - started
            route = getattr(scope.get("route"), "path", "unmatched")
            REQUESTS.labels(scope["method"], route, str(status)).inc()
            LATENCY.labels(route).observe(seconds)
            level = (
                logging.DEBUG
                if route in _PROBES
                else logging.WARNING
                if status >= 500
                else logging.INFO
            )
            if ACCESS_LOG.isEnabledFor(level):
                ACCESS_LOG.log(
                    level,
                    json.dumps(
                        {
                            "method": scope["method"],
                            "route": route,
                            "status": status,
                            "ms": round(seconds * 1000, 1),
                            "request_id": request_id,
                        },
                        separators=(",", ":"),
                    ),
                )


def exposition() -> tuple[bytes, str]:
    return generate_latest(), CONTENT_TYPE_LATEST
