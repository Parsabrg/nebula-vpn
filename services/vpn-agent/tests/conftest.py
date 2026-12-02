"""Shared test setup for the agent."""

from pathlib import Path

import pytest


@pytest.fixture(autouse=True)
def _alerts_in_tmp(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """The health check saves its findings for the control plane; in tests
    they go to a temporary folder, never the host's /var/lib/nebula."""

    monkeypatch.setenv("NEBULA_ALERTS_DIR", str(tmp_path / "alerts"))
