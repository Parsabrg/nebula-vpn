"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useState } from "react";
import { addUser } from "@/lib/users-actions";
import { ActivationCode } from "./activation-code";
import { CheckRow, Field } from "./field";
import { MutationButton } from "./mutation-button";

type Added = { id: string; code: string | null; expiresAt: string };

/** An account for someone who did not ask for one in the app. */
export function AddUser() {
  const router = useRouter();
  const [email, setEmail] = useState("");
  const [username, setUsername] = useState("");
  const [withAccess, setWithAccess] = useState(true);
  const [sendEmail, setSendEmail] = useState(true);
  const [added, setAdded] = useState<(Added & { email: string }) | null>(null);

  return (
    <>
      <div className="page-heading__actions">
        <MutationButton
          triggerLabel="Add user"
          triggerClassName="button button--primary"
          confirmTitle="Add a user"
          confirmLabel="Add user"
          confirmBody={
            <>
              <Field label="Email">
                {(control) => (
                  <input
                    {...control}
                    type="email"
                    required
                    maxLength={320}
                    autoComplete="off"
                    value={email}
                    onChange={(event) => setEmail(event.target.value)}
                  />
                )}
              </Field>
              <Field
                label="Username (optional)"
                hint="3 to 32 letters, digits, dots, hyphens or underscores."
              >
                {(control) => (
                  <input
                    {...control}
                    type="text"
                    pattern="[A-Za-z0-9][A-Za-z0-9_.\-]{1,30}[A-Za-z0-9]"
                    title="3 to 32 letters, digits, dots, hyphens or underscores, starting and ending with a letter or digit"
                    autoComplete="off"
                    autoCapitalize="none"
                    spellCheck={false}
                    value={username}
                    onChange={(event) => setUsername(event.target.value)}
                  />
                )}
              </Field>
              <fieldset className="field">
                <legend className="field__label">
                  How they set their password
                </legend>
                <label className="check-row">
                  <input
                    type="radio"
                    name="add-user-how"
                    checked={sendEmail}
                    onChange={() => setSendEmail(true)}
                  />
                  <span>Email them a link</span>
                </label>
                <label className="check-row">
                  <input
                    type="radio"
                    name="add-user-how"
                    checked={!sendEmail}
                    onChange={() => setSendEmail(false)}
                  />
                  <span>
                    Show me a code to pass on, for when email is not set up
                  </span>
                </label>
              </fieldset>
              <CheckRow checked={withAccess} onChange={setWithAccess}>
                Give access to all servers and protocols
              </CheckRow>
              <p className="field__hint">
                {withAccess
                  ? "They can connect as soon as they have set a password. You can take any of it away later."
                  : "They cannot connect until you give them a server and a protocol on their page."}
              </p>
            </>
          }
          action={() =>
            addUser({
              email: email.trim(),
              username: username.trim() || null,
              withAccess,
              sendEmail,
            })
          }
          onSuccess={(made) => {
            setAdded({ ...made, email: email.trim() });
            setEmail("");
            setUsername("");
            router.refresh();
          }}
        />
      </div>
      {added ? (
        <div className="notice add-user__done">
          <p role="status">
            Added {added.email}.{" "}
            {added.code === null
              ? "The activation email is queued. If it does not arrive, show an activation code on their page. "
              : ""}
            <Link href={`/users?user=${added.id}`}>Open their page</Link>
          </p>
          {added.code === null ? null : (
            <ActivationCode
              email={added.email}
              code={added.code}
              expiresAt={added.expiresAt}
            />
          )}
        </div>
      ) : null}
    </>
  );
}
