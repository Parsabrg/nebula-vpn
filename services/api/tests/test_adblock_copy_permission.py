"""A protocol's "-adblock" copy is allowed wherever the protocol is."""

import asyncio
from datetime import UTC, datetime, timedelta
from typing import Any
from unittest.mock import AsyncMock
from uuid import uuid4

import pytest

from nebula_api.models import ProtocolProfile, UserProtocolPermission
from nebula_api.models.types import CapabilityState
from nebula_api.provisioning.service import ProvisioningRejected, ProvisioningService

NOW = datetime(2026, 11, 29, tzinfo=UTC)


def _permission(state: str = CapabilityState.ENABLED.value, **kw: Any) -> UserProtocolPermission:
    return UserProtocolPermission(user_id=uuid4(), protocol_profile_id=uuid4(), state=state, **kw)


def _check(code: str, *answers: object) -> None:
    session = AsyncMock()
    session.scalar = AsyncMock(side_effect=list(answers))
    service = ProvisioningService.__new__(ProvisioningService)
    profile = ProtocolProfile(id=uuid4(), code=code)
    asyncio.run(service._require_permission(session, uuid4(), profile, NOW))


def test_a_copy_is_allowed_by_its_protocols_permission() -> None:
    # No permission on the copy; the base profile's id; its permission.
    _check("vmess-ws-adblock", None, uuid4(), _permission())


def test_a_copy_without_its_protocol_is_refused() -> None:
    with pytest.raises(ProvisioningRejected):
        _check("vmess-ws-adblock", None, uuid4(), None)
    with pytest.raises(ProvisioningRejected):
        _check("vmess-ws-adblock", None, uuid4(), _permission(expires_at=NOW - timedelta(1)))
    # No base profile of that name.
    with pytest.raises(ProvisioningRejected):
        _check("vmess-ws-adblock", None, None)


def test_a_plain_protocol_needs_its_own_permission() -> None:
    _check("vmess-ws", _permission())
    with pytest.raises(ProvisioningRejected):
        _check("vmess-ws", _permission(state=CapabilityState.DISABLED.value))
