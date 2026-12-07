"""One way for a route to fetch a service the app factory put on app.state.

A service that is not configured (no database, no Redis) answers 503, worded
by the caller, rather than an AttributeError's 500.
"""

from typing import cast

from fastapi import HTTPException, Request, status


def service_from[T](request: Request, name: str, kind: type[T], detail: str | None = None) -> T:
    service = getattr(request.app.state, name, None)
    if service is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE, detail=detail)
    # cast, not isinstance: tests put fakes on app.state.
    return cast(T, service)
