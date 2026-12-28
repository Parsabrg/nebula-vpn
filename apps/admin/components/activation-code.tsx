"use client";

import { CopyButton } from "./copy-button";
import { LocalTime } from "./local-time";

/** A code to pass on by hand, and what the person does with it. */
export function ActivationCode({
  email,
  code,
  expiresAt,
}: {
  email: string;
  code: string;
  expiresAt: string;
}) {
  return (
    <div role="status" className="field">
      <p>
        Send this code to {email}. In the app they choose{" "}
        <strong>I have a code</strong> on the sign-in screen, enter it and set a
        password. It works once, until <LocalTime value={expiresAt} />.
      </p>
      <code className="activation-code">{code}</code>
      <CopyButton text={code} label="Copy code" />
    </div>
  );
}
