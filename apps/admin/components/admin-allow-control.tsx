"use client";

import { useRouter } from "next/navigation";
import { useId, useState } from "react";
import type { AdminAllow } from "@/lib/admin-allow";
import { saveAdminAllow } from "@/lib/admin-allow-actions";
import { MutationButton } from "./mutation-button";

const ENTRY = /^([0-9.]+|[0-9a-fA-F:.]+)(\/[0-9]{1,3})?$/;

/** Who may open the panel: install.sh's NEBULA_ADMIN_ALLOW. */
export function AdminAllowControl({ initial }: { initial: AdminAllow }) {
  const router = useRouter();
  const id = useId();
  const [open, setOpen] = useState(initial.allow === "any");
  const [text, setText] = useState(
    initial.allow === "any" ? (initial.your_address ?? "") : initial.allow,
  );
  const [sent, setSent] = useState(false);
  const entries = text
    .split(",")
    .map((e) => e.trim())
    .filter(Boolean);
  const bad = entries.find((e) => !ENTRY.test(e));
  const allow = open ? "any" : entries.join(",");
  const busy =
    initial.job !== null && ["pending", "running"].includes(initial.job.state);
  const valid =
    open || (entries.length >= 1 && entries.length <= 32 && bad === undefined);
  return (
    <div className="auth-form">
      <p className="section-note">
        Addresses or ranges that may open this panel and the admin API; the apps
        are not affected. Your address here is{" "}
        <strong>{initial.your_address ?? "unknown"}</strong>, and a list without
        it is refused. Locked out anyway (a new address)? On the server: sudo
        NEBULA_ADMIN_ALLOW=any ./install.sh --configure.
      </p>
      {initial.job?.state === "failed" ? (
        <p role="alert">
          The last change was not made: {initial.job.reason ?? "unknown"}.
        </p>
      ) : null}
      {sent ? (
        <p role="status">Sent. The server applies it in a moment.</p>
      ) : null}
      <fieldset className="field">
        <legend className="field__label">Who may open the panel</legend>
        <label className="check-row">
          <input
            type="radio"
            name={`${id}-mode`}
            checked={open}
            onChange={() => setOpen(true)}
          />
          Any address
        </label>
        <label className="check-row">
          <input
            type="radio"
            name={`${id}-mode`}
            checked={!open}
            onChange={() => setOpen(false)}
          />
          Only these
        </label>
      </fieldset>
      {open ? null : (
        <div className="field">
          <label className="field__label" htmlFor={id}>
            Addresses and ranges
          </label>
          <p className="field__hint" id={`${id}-hint`}>
            Separated by commas, for example 203.0.113.7, 198.51.100.0/24.
          </p>
          <input
            id={id}
            aria-describedby={`${id}-hint${bad ? ` ${id}-error` : ""}`}
            aria-invalid={bad !== undefined}
            value={text}
            spellCheck={false}
            onChange={(event) => setText(event.target.value)}
          />
          {bad ? (
            <p className="field__error" id={`${id}-error`}>
              Not an address or range: {bad}
            </p>
          ) : null}
        </div>
      )}
      <div className="button-row">
        {valid && !busy ? (
          <MutationButton
            triggerLabel="Save"
            triggerClassName="button button--primary"
            confirmTitle="Change who may open the panel"
            confirmLabel="Save"
            confirmBody={
              <p>
                {open
                  ? "Anyone who knows the address can reach the sign-in page again."
                  : `Only ${allow} can open the panel and the admin API; everyone else gets an error page.`}
              </p>
            }
            action={() => saveAdminAllow(allow)}
            onSuccess={() => {
              setSent(true);
              router.refresh();
            }}
          />
        ) : (
          <button type="button" className="button button--primary" disabled>
            Save
          </button>
        )}
      </div>
    </div>
  );
}
