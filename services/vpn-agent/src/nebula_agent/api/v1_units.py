"""Which of this server's Nebula units have failed, for the control plane.

The first server's health check mails its own problems; a joined server has
no mail credentials of its own, so the control plane asks each one here and
reports for it (docs/runbooks/monitoring.md). An older agent answers 404,
which the control plane reads as "not known".

Read-only: systemctl only lists units, as the unprivileged agent may.
"""

import asyncio

from fastapi import APIRouter, Depends, HTTPException, status
from pydantic import BaseModel

from nebula_agent.api._dispatch import enforce_body_size_limit

router = APIRouter(prefix="/v1/units", tags=["units"])

_SYSTEMCTL = (
    "systemctl",
    "list-units",
    "--state=failed",
    "--plain",
    "--no-legend",
    "--no-pager",
    "nebula-*",
)


class FailedUnitsResponse(BaseModel):
    failed: list[str]


def failed_from(listing: str) -> list[str]:
    """Unit names from `systemctl list-units --plain --no-legend`. The alert
    units are left out: one fails only after the unit it reports on did, which
    is already listed."""

    names = (line.split()[0] for line in listing.splitlines() if line.strip())
    return sorted(name for name in names if not name.startswith("nebula-alert@"))


async def _list_failed() -> str:
    process = await asyncio.create_subprocess_exec(
        *_SYSTEMCTL, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL
    )
    try:
        out, _ = await asyncio.wait_for(process.communicate(), timeout=10)
    except TimeoutError:
        process.kill()
        raise
    if process.returncode != 0:
        raise RuntimeError(f"systemctl exited {process.returncode}")
    return out.decode("utf-8", "replace")


@router.post(
    "/failed",
    response_model=FailedUnitsResponse,
    dependencies=[Depends(enforce_body_size_limit)],
)
async def failed_units() -> FailedUnitsResponse:
    try:
        listing = await _list_failed()
    except (OSError, RuntimeError, TimeoutError) as error:
        raise HTTPException(status.HTTP_503_SERVICE_UNAVAILABLE, "units unknown") from error
    return FailedUnitsResponse(failed=failed_from(listing))
