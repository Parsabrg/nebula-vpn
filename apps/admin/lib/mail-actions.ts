"use server";

import { type ActionResult, toActionResult } from "@/lib/api/action-result";
import { apiFetch } from "@/lib/api/client";
import { ApiError } from "@/lib/api/http-error";

export interface MailChoice {
  provider: "smtp" | "resend";
  email_from: string;
  smtp_host: string;
  smtp_port: number;
  smtp_username: string;
  smtp_security: "starttls" | "tls" | "none";
  /** Empty: keep the saved one. */
  secret: string;
}

/** What the API refuses, in words an admin can act on. */
const REASONS: Record<string, string> = {
  email_from_invalid:
    "The sender must be an email address, e.g. Nebula <no-reply@example.org>.",
  smtp_host_invalid:
    "The SMTP host must be a server name, e.g. smtp.gmail.com.",
  smtp_username_invalid: "The SMTP username cannot contain line breaks.",
  smtp_needs_tls:
    "A username and password need STARTTLS or TLS, so they are not sent in the clear.",
  secret_invalid: "The password or API key cannot contain line breaks.",
  secret_required:
    "Enter the password or API key: none is saved for this provider yet.",
  settings_key_missing:
    "This server has no key to encrypt the password with. Run sudo ./install.sh once more, then save again.",
  recipient_invalid: "Enter one email address to send the test to.",
};

async function explained<T>(promise: Promise<T>): Promise<ActionResult<T>> {
  try {
    return { ok: true, data: await promise };
  } catch (error) {
    const reason =
      error instanceof ApiError && error.code ? REASONS[error.code] : undefined;
    if (reason !== undefined) {
      return { ok: false, code: "conflict", message: reason };
    }
    return toActionResult(Promise.reject(error));
  }
}

export async function saveMail(
  choice: MailChoice,
): Promise<ActionResult<null>> {
  return explained(
    apiFetch<null>("/v1/admin/mail", { method: "POST", body: choice }).then(
      () => null,
    ),
  );
}

/** Back to the installer's settings; the saved password is deleted. */
export async function resetMail(): Promise<ActionResult<null>> {
  return explained(
    apiFetch<null>("/v1/admin/mail/reset", { method: "POST", body: {} }).then(
      () => null,
    ),
  );
}

export async function sendTestMail(
  to: string,
): Promise<ActionResult<{ to: string }>> {
  return explained(
    apiFetch<{ to: string }>("/v1/admin/mail/test", {
      method: "POST",
      body: to.trim() ? { to: to.trim() } : {},
    }),
  );
}
