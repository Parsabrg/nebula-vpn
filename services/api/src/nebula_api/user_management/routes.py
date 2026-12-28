"""Admin-facing user listing, detail, and step-up-gated lifecycle mutation routes."""

from datetime import UTC, datetime
from typing import Literal, NoReturn, cast
from uuid import UUID, uuid4

from fastapi import APIRouter, HTTPException, Query, Request, Response, status

from nebula_api.accounts.service import (
    AccountRequestConflict,
    AccountRequestRateLimited,
    AccountRequestService,
    ActivationNotReissued,
)
from nebula_api.app_state import service_from
from nebula_api.auth.admin_authorization import authorize_admin_mutation, require_admin_session
from nebula_api.auth.http import apply_auth_response_headers, client_network_prefix
from nebula_api.auth.redis_state import AuthStateUnavailable
from nebula_api.models.types import AccountState, AdminRole
from nebula_api.usage.service import (
    FRESH,
    AccountUsage,
    DeviceActivity,
    UsageService,
    UserUsage,
)
from nebula_api.user_management.schemas import (
    ActivationCodeResponse,
    ActivationReissuedResponse,
    AddedUserResponse,
    AddUserRequest,
    ChangeIdentityRequest,
    DeviceListItem,
    GrantTrafficQuotaRequest,
    SetDeviceDnsProfileRequest,
    SetDeviceLimitRequest,
    SetDnsProfileRequest,
    SetExpiryRequest,
    SetTrafficRenewalRequest,
    TrafficAllowanceItem,
    UserDetailResponse,
    UserListItem,
    UserListResponse,
    UserListRow,
    UserSessionListItem,
)
from nebula_api.user_management.service import (
    DeviceSummary,
    IdentityNotChanged,
    RenewalNotSet,
    UserDetail,
    UserManagementRejected,
    UserManagementService,
    UserSessionSummary,
    UserSummary,
    UserView,
)

router = APIRouter(prefix="/v1/admin/users", tags=["admin-users"])

_GENERIC_DETAIL = "Request was not accepted"
_MUTATION_ROLES = frozenset({AdminRole.OWNER, AdminRole.OPERATOR})


def _service(request: Request) -> UserManagementService:
    return service_from(
        request,
        "user_management_service",
        UserManagementService,
        "User management is temporarily unavailable",
    )


def _raise_user_management_error(error: Exception) -> NoReturn:
    if isinstance(error, AuthStateUnavailable):
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="User management is temporarily unavailable",
        ) from None
    raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=_GENERIC_DETAIL) from None


def _to_user_item(summary: UserSummary) -> UserListItem:
    return UserListItem(
        id=summary.id,
        email=summary.email,
        username=summary.username,
        state=summary.state.value,
        device_limit=summary.device_limit,
        dns_profile=summary.dns_profile,
        expires_at=summary.expires_at,
        activated_at=summary.activated_at,
        disabled_at=summary.disabled_at,
        created_at=summary.created_at,
    )


def _to_device_item(summary: DeviceSummary) -> DeviceListItem:
    return DeviceListItem(
        id=summary.id,
        name=summary.name,
        platform=summary.platform,
        client_version=summary.client_version,
        state=summary.state.value,
        revoked_at=summary.revoked_at,
        dns_profile=summary.dns_profile,
    )


def _to_session_item(summary: UserSessionSummary) -> UserSessionListItem:
    return UserSessionListItem(
        id=summary.id,
        device_id=summary.device_id,
        state=summary.state.value,
        expires_at=summary.expires_at,
        last_seen_at=summary.last_seen_at,
        revoked_at=summary.revoked_at,
    )


def _to_traffic(usage: AccountUsage) -> TrafficAllowanceItem:
    return TrafficAllowanceItem(
        used_bytes=usage.total_bytes,
        quota_bytes=usage.quota_bytes,
        remaining_bytes=usage.remaining_bytes,
        exhausted_at=usage.exhausted_at,
        lifetime_bytes=usage.lifetime_bytes,
        renewal_day=usage.renewal_day,
        renews_at=usage.renews_at,
    )


def _to_user_row(summary: UserSummary, usage: UserUsage | None, now: datetime) -> UserListRow:
    row = UserListRow(**_to_user_item(summary).model_dump())
    if usage is None:
        return row
    activity: Literal["active", "quiet", "unknown"] = "quiet"
    if usage.last_used_at is not None and now - usage.last_used_at <= FRESH:
        activity = "active"
    elif usage.unread and summary.state is AccountState.ACTIVE:
        activity = "unknown"
    return row.model_copy(
        update={
            "activity": activity,
            "last_used_at": usage.last_used_at,
            "traffic": _to_traffic(usage.traffic),
        }
    )


def _with_activity(
    item: DeviceListItem,
    activity: DeviceActivity | None,
    app_seen_at: datetime | None,
    now: datetime,
) -> DeviceListItem:
    active_at = activity.tunnel_active_at if activity else None
    checked_at = activity.tunnel_checked_at if activity else None
    state: Literal["active", "quiet", "unknown"] = "unknown"
    if checked_at is not None and now - checked_at <= FRESH:
        state = "active" if active_at is not None and now - active_at <= FRESH else "quiet"
    return item.model_copy(
        update={
            "activity": state,
            "tunnel_active_at": active_at,
            "tunnel_checked_at": checked_at,
            "app_seen_at": app_seen_at,
        }
    )


def _to_detail(
    detail: UserDetail,
    usage: AccountUsage,
    activity: dict[UUID, DeviceActivity] | None = None,
    now: datetime | None = None,
) -> UserDetailResponse:
    now = now or datetime.now(UTC)
    app_seen: dict[UUID, datetime] = {}
    for session in detail.sessions:
        if session.last_seen_at is not None:
            seen = app_seen.get(session.device_id)
            app_seen[session.device_id] = (
                max(seen, session.last_seen_at) if seen else session.last_seen_at
            )
    return UserDetailResponse(
        user=_to_user_item(detail.user),
        devices=[
            _with_activity(
                _to_device_item(item), (activity or {}).get(item.id), app_seen.get(item.id), now
            )
            for item in detail.devices
        ],
        sessions=[_to_session_item(item) for item in detail.sessions],
        traffic=_to_traffic(usage),
    )


@router.get("/", response_model=UserListResponse)
async def list_users(
    request: Request,
    response: Response,
    state: str | None = None,
    search: str | None = Query(default=None, max_length=320),
    view: UserView | None = None,
    limit: int = Query(default=50, ge=1, le=200),
    offset: int = Query(default=0, ge=0),
) -> UserListResponse:
    await require_admin_session(request)
    now = datetime.now(UTC)
    page = await _service(request).list_users(
        state=state,
        search=search,
        view=view,
        limit=limit,
        offset=offset,
        online=await _usage(request).online_users(now) if view == "online" else None,
    )
    # The list is still worth having without the figures.
    usage = getattr(request.app.state, "usage_service", None)
    usages = await usage.usage_for_users([item.id for item in page.items], now) if usage else {}
    apply_auth_response_headers(response)
    return UserListResponse(
        items=[_to_user_row(item, usages.get(item.id), now) for item in page.items],
        total=page.total,
        limit=limit,
        offset=offset,
    )


def _usage(request: Request) -> UsageService:
    return service_from(
        request, "usage_service", UsageService, "Traffic accounting is temporarily unavailable"
    )


@router.get("/{user_id}", response_model=UserDetailResponse)
async def get_user(user_id: UUID, request: Request, response: Response) -> UserDetailResponse:
    await require_admin_session(request)
    detail = await _service(request).get_user_detail(user_id)
    if detail is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail=_GENERIC_DETAIL)
    usage_service = _usage(request)
    usage = await usage_service.usage_for_user(user_id)
    activity = await usage_service.activity_for_devices([item.id for item in detail.devices])
    apply_auth_response_headers(response)
    return _to_detail(detail, usage, activity)


@router.post("/{user_id}/traffic-quota", response_model=TrafficAllowanceItem)
async def grant_traffic_quota_route(
    user_id: UUID,
    payload: GrantTrafficQuotaRequest,
    request: Request,
    response: Response,
) -> TrafficAllowanceItem:
    """Grant an allowance, replacing whatever the account had.

    A grant rather than an edit: the new allowance starts at zero used, so an
    operator selling a top-up types the size of the thing they sold. Step-up
    is required for the same reason disabling an account is -- it decides
    whether somebody can use the service.
    """

    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    service = _service(request)
    detail = await service.get_user_detail(user_id)
    if detail is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail=_GENERIC_DETAIL)

    usage_service = _usage(request)
    try:
        await service.grant_traffic_quota(
            usage_service,
            user_id=user_id,
            admin_id=principal.admin_id,
            network_prefix=client_network_prefix(request),
            request_id=uuid4(),
            quota_bytes=payload.quota_bytes,
        )
    except (UserManagementRejected, AuthStateUnavailable) as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    return _to_traffic(await usage_service.usage_for_user(user_id))


@router.post("/{user_id}/traffic-renewal", response_model=TrafficAllowanceItem)
async def set_traffic_renewal_route(
    user_id: UUID,
    payload: SetTrafficRenewalRequest,
    request: Request,
    response: Response,
) -> TrafficAllowanceItem:
    """Start the allowance again every month on a day, or stop doing so."""

    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    service = _service(request)
    usage_service = _usage(request)
    try:
        await service.set_traffic_renewal(
            user_id=user_id, admin_id=principal.admin_id, request_id=uuid4(), day=payload.day
        )
    except RenewalNotSet as error:
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail=str(error)) from None
    except (UserManagementRejected, AuthStateUnavailable) as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    return _to_traffic(await usage_service.usage_for_user(user_id))


@router.post("/{user_id}/dns-profile", response_model=UserListItem)
async def set_dns_profile_route(
    user_id: UUID,
    payload: SetDnsProfileRequest,
    request: Request,
    response: Response,
) -> UserListItem:
    """Which resolver the account's tunnels get (default, ads or family),
    from each device's next connection."""

    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    service = _service(request)
    try:
        await service.set_dns_profile(
            user_id=user_id,
            admin_id=principal.admin_id,
            network_prefix=client_network_prefix(request),
            request_id=uuid4(),
            dns_profile=payload.dns_profile,
        )
    except (UserManagementRejected, AuthStateUnavailable) as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    refreshed = await service.get_user_detail(user_id)
    if refreshed is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail=_GENERIC_DETAIL)
    return _to_user_item(refreshed.user)


@router.post("/{user_id}/devices/{device_id}/dns-profile", response_model=DeviceListItem)
async def set_device_dns_profile_route(
    user_id: UUID,
    device_id: UUID,
    payload: SetDeviceDnsProfileRequest,
    request: Request,
    response: Response,
) -> DeviceListItem:
    """A device's own resolver profile; null follows the account's."""

    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    service = _service(request)
    try:
        await service.set_device_dns_profile(
            user_id=user_id,
            device_id=device_id,
            admin_id=principal.admin_id,
            network_prefix=client_network_prefix(request),
            request_id=uuid4(),
            dns_profile=payload.dns_profile,
        )
    except (UserManagementRejected, AuthStateUnavailable) as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    refreshed = await service.get_user_detail(user_id)
    device = next((d for d in refreshed.devices if d.id == device_id), None) if refreshed else None
    if device is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail=_GENERIC_DETAIL)
    return _to_device_item(device)


@router.post("/{user_id}/device-limit", response_model=UserListItem)
async def set_device_limit_route(
    user_id: UUID,
    payload: SetDeviceLimitRequest,
    request: Request,
    response: Response,
) -> UserListItem:
    """Set how many devices the account may have active at once.

    Step-up like the other mutations that decide what an account may do.
    Lowering it does not sign out devices already active; it stops the next
    one registering. The hardware match means a reinstalled app reuses its
    own slot rather than taking a new one.
    """

    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    service = _service(request)
    detail = await service.get_user_detail(user_id)
    if detail is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail=_GENERIC_DETAIL)
    try:
        await service.set_device_limit(
            user_id=user_id,
            admin_id=principal.admin_id,
            network_prefix=client_network_prefix(request),
            request_id=uuid4(),
            device_limit=payload.device_limit,
        )
    except (UserManagementRejected, AuthStateUnavailable) as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    refreshed = await service.get_user_detail(user_id)
    if refreshed is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail=_GENERIC_DETAIL)
    return _to_user_item(refreshed.user)


@router.post("/{user_id}/identity", response_model=UserListItem)
async def change_identity_route(
    user_id: UUID,
    payload: ChangeIdentityRequest,
    request: Request,
    response: Response,
) -> UserListItem:
    """Correct the account's email or username (step-up, audited)."""

    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    try:
        summary = await _service(request).change_identity(
            user_id=user_id,
            admin_id=principal.admin_id,
            request_id=uuid4(),
            email=payload.email,
            username=payload.username,
        )
    except IdentityNotChanged as error:
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail=str(error)) from None
    except (UserManagementRejected, AuthStateUnavailable) as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    return _to_user_item(summary)


@router.post("/{user_id}/expiry", response_model=UserListItem)
async def set_expiry_route(
    user_id: UUID,
    payload: SetExpiryRequest,
    request: Request,
    response: Response,
) -> UserListItem:
    """Set or clear the account's expiry date; step-up like the other limits."""

    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    service = _service(request)
    detail = await service.get_user_detail(user_id)
    if detail is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail=_GENERIC_DETAIL)
    try:
        await service.set_expiry(
            user_id=user_id,
            admin_id=principal.admin_id,
            network_prefix=client_network_prefix(request),
            request_id=uuid4(),
            expires_at=payload.expires_at,
        )
    except (UserManagementRejected, AuthStateUnavailable) as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    refreshed = await service.get_user_detail(user_id)
    if refreshed is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail=_GENERIC_DETAIL)
    return _to_user_item(refreshed.user)


@router.post("/{user_id}/disable", response_model=UserListItem)
async def disable_user(user_id: UUID, request: Request, response: Response) -> UserListItem:
    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    try:
        summary = await _service(request).disable_user(
            user_id=user_id,
            admin_id=principal.admin_id,
            network_prefix=client_network_prefix(request),
            request_id=uuid4(),
        )
    except (UserManagementRejected, AuthStateUnavailable) as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    return _to_user_item(summary)


@router.post("/{user_id}/reactivate", response_model=UserListItem)
async def reactivate_user(user_id: UUID, request: Request, response: Response) -> UserListItem:
    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    try:
        summary = await _service(request).reactivate_user(
            user_id=user_id,
            admin_id=principal.admin_id,
            network_prefix=client_network_prefix(request),
            request_id=uuid4(),
        )
    except (UserManagementRejected, AuthStateUnavailable) as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    return _to_user_item(summary)


@router.post("/", response_model=AddedUserResponse, status_code=status.HTTP_201_CREATED)
async def add_user(
    payload: AddUserRequest, request: Request, response: Response
) -> AddedUserResponse:
    """An account for someone who did not ask for one in the app."""

    # Step-up as for showing a code: the answer may hold one.
    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    accounts = service_from(
        request,
        "account_request_service",
        AccountRequestService,
        "User management is temporarily unavailable",
    )
    try:
        added = await accounts.add_user(
            email=payload.email,
            username=payload.username,
            admin_id=principal.admin_id,
            network_prefix=client_network_prefix(request),
            request_id=uuid4(),
            with_access=payload.with_access,
            send=payload.send_email,
        )
    except AccountRequestRateLimited as error:
        raise HTTPException(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            detail=_GENERIC_DETAIL,
            headers={"Retry-After": str(error.retry_after_seconds)},
        ) from None
    except AccountRequestConflict as error:
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail=str(error)) from None
    except AuthStateUnavailable as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    return AddedUserResponse(id=added.user_id, code=added.code, expires_at=added.expires_at)


@router.post("/{user_id}/reissue-activation", response_model=ActivationReissuedResponse)
async def reissue_activation(
    user_id: UUID, request: Request, response: Response
) -> ActivationReissuedResponse:
    """Send the activation link again (the CLI's reissue-activation)."""

    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    accounts = cast(
        AccountRequestService | None, getattr(request.app.state, "account_request_service", None)
    )
    detail = await _service(request).get_user_detail(user_id)
    if detail is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail=_GENERIC_DETAIL)
    if accounts is None:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="User management is temporarily unavailable",
        )
    try:
        expires_at = await accounts.reissue_activation(
            email=detail.user.email, admin_id=principal.admin_id
        )
    except ActivationNotReissued as error:
        # Says why (already active, no request on file); only admins see it.
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail=str(error)) from None
    except AuthStateUnavailable as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    return ActivationReissuedResponse(expires_at=expires_at)


@router.post("/{user_id}/activation-code", response_model=ActivationCodeResponse)
async def activation_code(
    user_id: UUID, request: Request, response: Response
) -> ActivationCodeResponse:
    """A new activation code to pass on by hand; nothing is emailed."""

    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    accounts = cast(
        AccountRequestService | None, getattr(request.app.state, "account_request_service", None)
    )
    detail = await _service(request).get_user_detail(user_id)
    if detail is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail=_GENERIC_DETAIL)
    if accounts is None:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="User management is temporarily unavailable",
        )
    try:
        code, expires_at = await accounts.show_activation(
            email=detail.user.email, admin_id=principal.admin_id
        )
    except ActivationNotReissued as error:
        # Says why (already active, no request on file); only admins see it.
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail=str(error)) from None
    except AuthStateUnavailable as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    return ActivationCodeResponse(code=code, expires_at=expires_at)


@router.post("/{user_id}/delete", status_code=status.HTTP_204_NO_CONTENT)
async def delete_user(user_id: UUID, request: Request, response: Response) -> Response:
    """Delete the account strictly, as its owner can from the app."""

    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    try:
        await _service(request).delete_user(
            user_id=user_id, admin_id=principal.admin_id, request_id=uuid4()
        )
    except (UserManagementRejected, AuthStateUnavailable) as error:
        _raise_user_management_error(error)
    response.status_code = status.HTTP_204_NO_CONTENT
    apply_auth_response_headers(response)
    return response


@router.post("/{user_id}/devices/{device_id}/revoke", response_model=DeviceListItem)
async def revoke_device(
    user_id: UUID, device_id: UUID, request: Request, response: Response
) -> DeviceListItem:
    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    try:
        summary = await _service(request).revoke_device(
            user_id=user_id,
            device_id=device_id,
            admin_id=principal.admin_id,
            network_prefix=client_network_prefix(request),
            request_id=uuid4(),
        )
    except (UserManagementRejected, AuthStateUnavailable) as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    return _to_device_item(summary)


@router.post("/{user_id}/sessions/{session_id}/revoke", response_model=UserSessionListItem)
async def revoke_session(
    user_id: UUID, session_id: UUID, request: Request, response: Response
) -> UserSessionListItem:
    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    try:
        summary = await _service(request).revoke_session(
            user_id=user_id,
            session_id=session_id,
            admin_id=principal.admin_id,
            network_prefix=client_network_prefix(request),
            request_id=uuid4(),
        )
    except (UserManagementRejected, AuthStateUnavailable) as error:
        _raise_user_management_error(error)
    apply_auth_response_headers(response)
    return _to_session_item(summary)
