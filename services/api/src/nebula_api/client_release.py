"""The newest client release, for apps that cannot ask GitHub.

The apps look for updates on the repository's GitHub releases, which
networks in Iran often cannot reach. This hands signed-in apps the same
answer from the control plane, which can: the release GitHub marks Latest
(promoting a release is what offers it), looked up here at most once an
hour. `NEBULA_CLIENT_LATEST_VERSION`, when set, overrides it -- for a
deployment that holds its users on an older version, or cannot reach GitHub
either.

Session-gated like /v1/routes: it costs nothing to keep it to accounts, and
every unauthenticated route is attack surface.
"""

import asyncio
import re
import time
from typing import Annotated, cast

import httpx
from fastapi import APIRouter, Depends, Request, Response

from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.auth.schemas import AuthModel
from nebula_api.auth.user_authorization import require_user_session
from nebula_api.auth.user_service import AuthenticatedUser
from nebula_api.settings import Settings

router = APIRouter(prefix="/v1/client", tags=["client"])

_FRESH_FOR = 3600.0
# A failed lookup is asked again sooner, so a brief outage is not an hour.
_RETRY_AFTER = 300.0
_VERSION = re.compile(r"\d+(\.\d+){1,3}")

_lock = asyncio.Lock()
# repository -> (asked at, answer, whether the lookup worked)
_cache: dict[str, tuple[float, str | None, bool]] = {}


class ClientReleaseResponse(AuthModel):
    # None when nothing is known: the app then offers nothing.
    version: str | None


async def _from_github(repository: str) -> str | None:
    async with httpx.AsyncClient(timeout=8) as client:
        response = await client.get(
            f"https://api.github.com/repos/{repository}/releases/latest",
            headers={"accept": "application/vnd.github+json"},
        )
        response.raise_for_status()
        tag = str(response.json().get("tag_name", "")).strip().removeprefix("v")
    return tag if _VERSION.fullmatch(tag) else None


async def latest_version(settings: Settings) -> str | None:
    if settings.client_latest_version:
        return settings.client_latest_version
    repository = settings.client_releases_repository
    if not repository:
        return None
    async with _lock:
        now = time.monotonic()
        cached = _cache.get(repository)
        if cached is not None and now - cached[0] < (_FRESH_FOR if cached[2] else _RETRY_AFTER):
            return cached[1]
        try:
            version = await _from_github(repository)
        except (httpx.HTTPError, ValueError):
            # Keep what was known: an outage does not take the offer away.
            _cache[repository] = (now, cached[1] if cached else None, False)
            return _cache[repository][1]
        _cache[repository] = (now, version, True)
        return version


@router.get("/release", response_model=ClientReleaseResponse)
async def latest_client_release(
    request: Request,
    response: Response,
    principal: Annotated[AuthenticatedUser, Depends(require_user_session)],
) -> ClientReleaseResponse:
    del principal  # Required for the session gate; the answer is the same for everyone.
    settings = cast(Settings, request.app.state.settings)
    version = await latest_version(settings)
    apply_auth_response_headers(response)
    return ClientReleaseResponse(version=version)
