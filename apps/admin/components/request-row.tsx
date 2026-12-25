"use client";

import { useState, useTransition } from "react";
import {
  approveAccountRequest,
  rejectAccountRequest,
} from "@/lib/account-requests-actions";
import { answered } from "@/lib/api/action-result";
import type { AccountRequestListItem } from "@/lib/account-requests";
import { ConfirmDialog } from "./confirm-dialog";
import { useAnnounce } from "./decision-notes";
import { CheckRow } from "./field";
import { endedSession } from "@/lib/end-session";
import { LocalTime } from "@/components/local-time";
import { label } from "@/lib/labels";

// Queued, not delivered: only the worker learns whether mail works at all.
const EMAIL_ON_ITS_WAY =
  "The activation email is queued. If it does not arrive, open the person under Users and choose Show activation code.";

/** Approving would be refused; say why before anyone presses it. */
function TakenNote({ children }: { children: string }) {
  return <small className="taken-note">{children}</small>;
}

export function RequestRow({ request }: { request: AccountRequestListItem }) {
  const [approveOpen, setApproveOpen] = useState(false);
  const [rejectOpen, setRejectOpen] = useState(false);
  const [reason, setReason] = useState("");
  const [withAccess, setWithAccess] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [decision, setDecision] = useState<"approved" | "rejected" | null>(
    null,
  );
  const [pending, startTransition] = useTransition();
  const announce = useAnnounce();

  function openApprove() {
    setError(null);
    setApproveOpen(true);
  }

  function openReject() {
    setError(null);
    setRejectOpen(true);
  }

  function handleApprove() {
    startTransition(async () => {
      const result = await answered(
        approveAccountRequest(request.id, withAccess),
      );
      if (result.ok) {
        setApproveOpen(false);
        setDecision("approved");
        announce(`Approved ${request.email}. ${EMAIL_ON_ITS_WAY}`);
      } else if (!endedSession(result)) {
        setError(result.message);
      }
    });
  }

  function handleReject() {
    startTransition(async () => {
      const result = await answered(
        rejectAccountRequest(request.id, reason.trim() || null),
      );
      if (result.ok) {
        setRejectOpen(false);
        setDecision("rejected");
        announce(`Rejected ${request.email}: a not-approved email was sent.`);
      } else if (!endedSession(result)) {
        setError(result.message);
      }
    });
  }

  const requestedAt = <LocalTime value={request.createdAt} />;

  if (decision) {
    return (
      <tr>
        <td data-label="Email">{request.email}</td>
        <td data-label="Username">{request.username ?? "—"}</td>
        <td data-label="Requested">{requestedAt}</td>
        <td data-label="Actions">
          <span className={`badge badge--${decision}`}>{label(decision)}</span>{" "}
          <small>
            {decision === "approved"
              ? EMAIL_ON_ITS_WAY
              : "A not-approved email was sent"}
          </small>
        </td>
      </tr>
    );
  }

  return (
    <tr>
      <td data-label="Email">
        {request.email}
        {request.taken.includes("email") ? (
          <TakenNote>An account already uses this email.</TakenNote>
        ) : null}
      </td>
      <td data-label="Username">
        {request.username ?? "—"}
        {request.taken.includes("username") ? (
          <TakenNote>Another account has this username.</TakenNote>
        ) : null}
      </td>
      <td data-label="Requested">{requestedAt}</td>
      <td data-label="Actions" className="data-table__actions">
        {/* Reject, then Approve: the design's order, the safe one first. */}
        <button
          type="button"
          className="button button--small button--danger-outline"
          onClick={openReject}
        >
          Reject
        </button>
        <button
          type="button"
          className="button button--small button--primary"
          onClick={openApprove}
        >
          Approve
        </button>
        <ConfirmDialog
          open={approveOpen}
          onOpenChange={setApproveOpen}
          title={`Approve ${request.email}`}
          confirmLabel="Approve"
          pending={pending}
          error={error}
          onConfirm={handleApprove}
        >
          <p>
            This sends an activation email to {request.email}. Without a mail
            service, pass on the activation code instead: it is on the
            person&rsquo;s page under Users.
          </p>
          <CheckRow checked={withAccess} onChange={setWithAccess}>
            Give access to all servers and protocols
          </CheckRow>
          <p className="field__hint">
            {withAccess
              ? "They can connect as soon as they have set a password. You can take any of it away later."
              : "They cannot connect until you give them a server and a protocol on their page."}
          </p>
        </ConfirmDialog>
        <ConfirmDialog
          open={rejectOpen}
          onOpenChange={setRejectOpen}
          title={`Reject ${request.email}`}
          confirmLabel="Reject"
          danger
          pending={pending}
          error={error}
          onConfirm={handleReject}
        >
          <div className="field">
            <label
              htmlFor={`reject-reason-${request.id}`}
              className="field__label"
            >
              Note for admins (optional)
            </label>
            <textarea
              id={`reject-reason-${request.id}`}
              value={reason}
              onChange={(event) => {
                setReason(event.target.value);
              }}
            />
          </div>
          <p>
            {request.email} gets a short &ldquo;not approved&rdquo; email; the
            note is kept with the request and is not sent.
          </p>
        </ConfirmDialog>
      </td>
    </tr>
  );
}
