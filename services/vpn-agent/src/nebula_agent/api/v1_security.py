"""This server's latest security findings, for the control plane to mail.

The health check (root, every 20 minutes) writes what security_check found to
findings.json; a joined server has no mail credentials, so the control plane
asks here on its own check and reports for it, as it does for failed units.
The same call carries the deployment's traffic limit from the admin panel,
saved to settings.json for the next check here. Both files live in the
alerts directory (root:nebula-agent, setgid), which both may write.
"""

import json
import os
import sys
from datetime import UTC, datetime
from pathlib import Path
from typing import Annotated

from fastapi import APIRouter, Depends, Request
from pydantic import BaseModel, Field

from nebula_agent.api._dispatch import enforce_body_size_limit
from nebula_agent.settings import Settings

router = APIRouter(prefix="/v1/security", tags=["security"])


class SecurityRequest(BaseModel):
    # None: leave this server's own setting (agent.env) as it is.
    traffic_gb_per_day: int | None = Field(default=None, ge=0, le=1_000_000)


class Finding(BaseModel):
    summary: str
    detail: str


class SecurityResponse(BaseModel):
    # None: the health check has not written findings yet (or is too old).
    checked_at: datetime | None
    findings: list[Finding]


def read_findings(path: Path) -> SecurityResponse:
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
        return SecurityResponse(
            checked_at=datetime.fromisoformat(raw["checked_at"]),
            findings=[Finding(**item) for item in raw["findings"]],
        )
    except (OSError, ValueError, KeyError, TypeError):
        return SecurityResponse(checked_at=None, findings=[])


def write_findings(path: Path, findings: list[Finding], now: datetime) -> None:
    """Root writes; the agent's group reads (mode 0640, the group from the
    setgid folder)."""

    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + ".tmp")
    body = json.dumps(
        {
            "checked_at": now.astimezone(UTC).isoformat(),
            "findings": [f.model_dump() for f in findings],
        }
    )
    # Root writes here and the agent's user may too: never through a link it
    # could have left under this name.
    no_link = getattr(os, "O_NOFOLLOW", 0)
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | no_link, 0o640)
    with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
        handle.write(body)
    # Set, not asked of os.open: the units' UMask=0077 would make it 0600.
    os.chmod(temporary, 0o640)
    temporary.replace(path)


def saved_traffic_limit(path: Path) -> int | None:
    """The limit the control plane last sent, or None."""
    try:
        value = json.loads(path.read_text(encoding="utf-8"))["traffic_gb_per_day"]
    except (OSError, ValueError, KeyError, TypeError):
        return None
    return value if isinstance(value, int) and value >= 0 else None


def _settings(request: Request) -> Settings:
    settings: Settings = request.app.state.settings
    return settings


@router.post("", response_model=SecurityResponse, dependencies=[Depends(enforce_body_size_limit)])
def security(
    payload: SecurityRequest, settings: Annotated[Settings, Depends(_settings)]
) -> SecurityResponse:
    folder = Path(str(settings.alerts_dir))
    if payload.traffic_gb_per_day is not None:
        target = folder / "settings.json"
        wanted = json.dumps({"traffic_gb_per_day": payload.traffic_gb_per_day})
        try:
            if not (target.is_file() and target.read_text(encoding="utf-8") == wanted):
                folder.mkdir(parents=True, exist_ok=True)
                temporary = target.with_name(target.name + ".tmp")
                temporary.write_text(wanted, encoding="utf-8")
                temporary.replace(target)
        except OSError as error:  # the findings are still worth handing over
            print(f"traffic limit not saved: {error}", file=sys.stderr)
    return read_findings(folder / "findings.json")
