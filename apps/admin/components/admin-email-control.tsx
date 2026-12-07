"use client";

import { useRouter } from "next/navigation";
import { useId, useState } from "react";
import type { AdminEmail } from "@/lib/admin-email";
import { type ServerOutcome, saveAdminEmail } from "@/lib/admin-email-actions";
import { MutationButton } from "./mutation-button";

const EMAIL =
  /^[A-Za-z0-9_][A-Za-z0-9._%+-]{0,63}@[A-Za-z0-9-]{1,63}(\.[A-Za-z0-9-]{1,63})+$/;

const OUTCOME: Record<string, string> = {
  sent: "sent",
  busy: "busy with another change; save again in a few minutes",
  unreachable: "did not answer; save again once it is up",
  too_old: "its agent is too old; update the server first",
};

/** install.sh's NEBULA_ADMIN_EMAIL: certbot's contact on every server. */
export function AdminEmailControl({ initial }: { initial: AdminEmail }) {
  const router = useRouter();
  const id = useId();
  const [email, setEmail] = useState(initial.email ?? "");
  const [outcomes, setOutcomes] = useState<ServerOutcome[] | null>(null);
  const value = email.trim();
  const valid = EMAIL.test(value) && value !== initial.email;
  const bad = value !== "" && !EMAIL.test(value);
  return (
    <div className="auth-form">
      <div className="field">
        <label className="field__label" htmlFor={id}>
          Admin email
        </label>
        <p className="field__hint" id={`${id}-hint`}>
          Let&apos;s Encrypt writes here about every server&apos;s certificate,
          and the installer uses it when run again. It does not change the
          address anyone signs in with, or where alerts go.
        </p>
        <input
          id={id}
          type="email"
          autoComplete="off"
          aria-describedby={`${id}-hint${bad ? ` ${id}-error` : ""}`}
          aria-invalid={bad}
          value={email}
          onChange={(event) => setEmail(event.target.value)}
        />
        {bad ? (
          <p className="field__error" id={`${id}-error`}>
            Enter one email address, such as ops@example.com.
          </p>
        ) : null}
      </div>
      {outcomes ? (
        <ul role="status" aria-label="Servers">
          {outcomes.map((o) => (
            <li key={o.server_code}>
              {o.server_code}: {OUTCOME[o.outcome] ?? o.outcome}
            </li>
          ))}
        </ul>
      ) : null}
      <div className="button-row">
        {valid ? (
          <MutationButton
            triggerLabel="Save"
            triggerClassName="button button--primary"
            confirmTitle="Change the admin email"
            confirmLabel="Save"
            confirmBody={
              <p>
                Every server tells Let&apos;s Encrypt that certificate notices
                now go to {value}.
              </p>
            }
            action={() => saveAdminEmail(value)}
            onSuccess={(data) => {
              setOutcomes(data.servers);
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
