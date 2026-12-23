"use client";

import { useState } from "react";
import { RecoveryCodeActions } from "./login-flow";
import { useSteppedUpPost } from "./own-sign-in";

/**
 * New single-use recovery codes, replacing the old ones. There was no way to
 * do this from the panel: codes that leaked stayed
 * valid with nothing an admin could do about it.
 */
export function RecoveryCodesRotate() {
  const { post, run, modal } = useSteppedUpPost();
  const [codes, setCodes] = useState<string[] | null>(null);
  const [confirming, setConfirming] = useState(false);
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string | null>(null);

  function rotate() {
    setError(null);
    run(async () => {
      setPending(true);
      try {
        const sent = await post<{ recovery_codes: string[] }>(
          "/api/admin/auth/recovery-codes/rotate",
          {},
        );
        if (sent === null) return false;
        if (sent.ok) setCodes(sent.body.recovery_codes);
        else setError(sent.message);
        return true;
      } finally {
        setPending(false);
      }
    });
  }

  if (codes) {
    return (
      <div>
        <p role="status">
          Your old recovery codes no longer work. Save these now; they will not
          be shown again.
        </p>
        <ol className="recovery-codes" aria-label="Recovery codes">
          {codes.map((code) => (
            <li key={code}>{code}</li>
          ))}
        </ol>
        <RecoveryCodeActions codes={codes} />
      </div>
    );
  }

  return (
    <div>
      <p>
        Each code signs you in once if you lose your authenticator. Replace them
        if they may have been seen by someone else.
      </p>
      {confirming ? (
        <div className="readiness__actions">
          <button
            type="button"
            className="button button--primary"
            disabled={pending}
            onClick={rotate}
          >
            {pending ? "Replacing…" : "Replace my codes"}
          </button>
          <button
            type="button"
            className="button"
            disabled={pending}
            onClick={() => setConfirming(false)}
          >
            Cancel
          </button>
        </div>
      ) : (
        <button
          type="button"
          className="button"
          onClick={() => setConfirming(true)}
        >
          Generate new recovery codes
        </button>
      )}
      {error ? <p role="alert">{error}</p> : null}
      {modal}
    </div>
  );
}
