"use client";

import { useRouter } from "next/navigation";
import { useState, useTransition } from "react";
import { answered } from "@/lib/api/action-result";
import { endedSession } from "@/lib/end-session";
import type { MailSettings } from "@/lib/mail";
import type { MailChoice } from "@/lib/mail-actions";
import { resetMail, saveMail, sendTestMail } from "@/lib/mail-actions";
import { Field, useFieldErrors } from "./field";
import { MutationButton } from "./mutation-button";

const PORTS = { starttls: 587, tls: 465, none: 25 } as const;

/** What the last test email did, in plain words. */
export function testOutcome(test: MailSettings["last_test"]): string | null {
  if (test === null) return null;
  switch (test.state) {
    case "sent":
      return `Sent to ${test.to}. If it is not in the inbox, look in spam.`;
    case "failed":
      return `Not sent to ${test.to}: the mail server refused it. Check the settings and the password or key, then test again.`;
    case "cancelled":
      return `The test to ${test.to} was cancelled.`;
    default:
      return test.result_code === "send_failed"
        ? `Not sent to ${test.to} yet: the mail server refused it; trying again shortly. Check the settings.`
        : `Sending to ${test.to}... refresh in a few seconds.`;
  }
}

/** SMTP or Resend, the sender, and a test email. */
export function MailControl({ initial }: { initial: MailSettings }) {
  const router = useRouter();
  const [provider, setProvider] = useState(initial.provider ?? "smtp");
  const [from, setFrom] = useState(initial.email_from ?? "");
  const [host, setHost] = useState(initial.smtp_host);
  const [port, setPort] = useState(String(initial.smtp_port));
  const [user, setUser] = useState(initial.smtp_username);
  const [security, setSecurity] = useState(initial.smtp_security);
  const [secret, setSecret] = useState("");
  const [to, setTo] = useState("");
  const [testNote, setTestNote] = useState<string | null>(null);
  const [testing, startTest] = useTransition();

  const draft: MailChoice = {
    provider,
    email_from: from.trim(),
    smtp_host: provider === "smtp" ? host.trim() : "",
    smtp_port: Number(port) || 587,
    smtp_username: provider === "smtp" ? user.trim() : "",
    smtp_security: security,
    secret,
  };
  // A saved password belongs to the provider it was saved with.
  const keepsSecret =
    initial.secret_saved && initial.provider === provider && secret === "";
  const needsSecret = provider === "resend" || draft.smtp_username !== "";
  const { shown, leave, revealAll } = useFieldErrors();
  const errors = {
    from: draft.email_from.includes("@")
      ? null
      : "Enter the sender's address, e.g. Nebula <you@gmail.com>.",
    host:
      provider === "resend" || draft.smtp_host !== ""
        ? null
        : "Enter the SMTP server's name.",
    secret:
      !needsSecret || secret !== "" || keepsSecret
        ? null
        : provider === "resend"
          ? "Enter the API key."
          : "Enter the password.",
  };
  // Shown at once: it follows from a choice, not from typing.
  const securityError =
    provider === "smtp" && draft.smtp_username && security === "none"
      ? "A username and password need STARTTLS or TLS."
      : null;
  const ready =
    Object.values(errors).every((error) => error === null) &&
    securityError === null;
  const outcome = testOutcome(initial.last_test);

  return (
    <>
      <p className="setting-note">
        {initial.saved
          ? "Using the settings saved here."
          : "Using the settings chosen when the server was installed. Saving here replaces them."}
      </p>
      <Field label="Send with">
        {(control) => (
          <select
            {...control}
            value={provider}
            onChange={(event) =>
              setProvider(event.target.value as MailChoice["provider"])
            }
          >
            <option value="smtp">
              SMTP server (Gmail, Zoho, your host&apos;s)
            </option>
            <option value="resend">Resend (resend.com)</option>
          </select>
        )}
      </Field>
      <Field
        label="Send emails from"
        error={shown("from", errors.from)}
        hint={
          provider === "resend"
            ? "Must be on a domain verified in your Resend account, e.g. Nebula <no-reply@example.org>."
            : "Usually the SMTP account's own address, e.g. Nebula <you@gmail.com>."
        }
      >
        {(control) => (
          <input
            {...control}
            value={from}
            maxLength={320}
            spellCheck={false}
            autoCapitalize="off"
            onBlur={leave("from")}
            onChange={(event) => setFrom(event.target.value)}
          />
        )}
      </Field>
      {provider === "smtp" ? (
        <>
          <Field
            label="SMTP host"
            hint="e.g. smtp.gmail.com"
            error={shown("host", errors.host)}
          >
            {(control) => (
              <input
                {...control}
                value={host}
                maxLength={253}
                spellCheck={false}
                autoCapitalize="off"
                onBlur={leave("host")}
                onChange={(event) => setHost(event.target.value)}
              />
            )}
          </Field>
          <Field
            label="Encryption"
            hint="STARTTLS on 587 is the usual; TLS on 465 for some providers."
            error={securityError}
          >
            {(control) => (
              <select
                {...control}
                value={security}
                onChange={(event) => {
                  const next = event.target
                    .value as MailChoice["smtp_security"];
                  setSecurity(next);
                  setPort(String(PORTS[next]));
                }}
              >
                <option value="starttls">STARTTLS</option>
                <option value="tls">TLS</option>
                <option value="none">None (no username or password)</option>
              </select>
            )}
          </Field>
          <Field label="Port">
            {(control) => (
              <input
                {...control}
                inputMode="numeric"
                value={port}
                onChange={(event) => setPort(event.target.value)}
              />
            )}
          </Field>
          <Field
            label="Username"
            hint="Leave empty for a server that needs no sign-in."
          >
            {(control) => (
              <input
                {...control}
                value={user}
                maxLength={320}
                spellCheck={false}
                autoCapitalize="off"
                autoComplete="off"
                onChange={(event) => setUser(event.target.value)}
              />
            )}
          </Field>
        </>
      ) : null}
      {needsSecret ? (
        <Field
          error={shown("secret", errors.secret)}
          label={provider === "resend" ? "API key" : "Password"}
          hint={
            keepsSecret ||
            (initial.secret_saved && initial.provider === provider)
              ? "Saved (encrypted). Leave empty to keep it."
              : provider === "smtp"
                ? "For Gmail, an app password (Google account > Security > App passwords)."
                : "From resend.com > API Keys. Stored encrypted; never shown again."
          }
        >
          {(control) => (
            <input
              {...control}
              type="password"
              value={secret}
              maxLength={1024}
              autoComplete="new-password"
              onBlur={leave("secret")}
              onChange={(event) => setSecret(event.target.value)}
            />
          )}
        </Field>
      ) : null}
      {needsSecret && !initial.key_ready ? (
        <p className="notice notice--warning" role="alert">
          This server has no key to encrypt a password with yet. Run{" "}
          <code>sudo ./install.sh</code> once more on it, then save here.
        </p>
      ) : null}
      <div className="button-row">
        {ready ? (
          <MutationButton
            triggerLabel="Save"
            triggerClassName="button button--primary"
            confirmTitle="Save email settings"
            confirmLabel="Save"
            confirmBody={
              <p>
                Every email (sign-up, password reset, alerts) is sent this way
                from the next minute. Send a test after saving.
              </p>
            }
            action={() => saveMail(draft)}
            onSuccess={() => {
              setSecret("");
              router.refresh();
            }}
          />
        ) : (
          <button
            type="button"
            className="button button--primary"
            onClick={revealAll}
          >
            Save
          </button>
        )}
        {initial.saved ? (
          <MutationButton
            triggerLabel="Use the installer's settings"
            triggerClassName="button"
            confirmTitle="Use the installer's settings again"
            confirmLabel="Use them"
            confirmBody={
              <p>
                The settings saved here, and their password or key, are deleted.
                Email goes out as set up when the server was installed.
              </p>
            }
            action={() => resetMail()}
            onSuccess={() => router.refresh()}
          />
        ) : null}
      </div>

      <h3 className="setting-card__subhead">Test</h3>
      <Field label="Send a test email to" hint="Empty: your own address.">
        {(control) => (
          <input
            {...control}
            type="email"
            value={to}
            maxLength={320}
            onChange={(event) => setTo(event.target.value)}
          />
        )}
      </Field>
      <button
        type="button"
        className="button"
        disabled={testing}
        onClick={() =>
          startTest(async () => {
            const result = await answered(sendTestMail(to));
            if (endedSession(result)) return;
            setTestNote(
              result.ok ? `Queued for ${result.data.to}.` : result.message,
            );
            router.refresh();
          })
        }
      >
        {testing ? "Sending..." : "Send test email"}
      </button>
      {testNote ? <p role="status">{testNote}</p> : null}
      {outcome ? <p className="setting-note">Last test: {outcome}</p> : null}
    </>
  );
}
