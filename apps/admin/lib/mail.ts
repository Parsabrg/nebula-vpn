import "server-only";
import { apiFetch } from "@/lib/api/client";

/** Email delivery as the API serves it (snake_case). */
export interface MailSettings {
  /** False: the installer's settings are in use. */
  saved: boolean;
  provider: "smtp" | "resend" | null;
  email_from: string | null;
  smtp_host: string;
  smtp_port: number;
  smtp_username: string;
  smtp_security: "starttls" | "tls" | "none";
  secret_saved: boolean;
  /** Whether this server can encrypt a password (its settings key exists). */
  key_ready: boolean;
  last_test: {
    state: "pending" | "sending" | "sent" | "failed" | "cancelled";
    result_code: string | null;
    to: string;
    at: string;
  } | null;
}

export async function getMailSettings(): Promise<MailSettings> {
  return apiFetch<MailSettings>("/v1/admin/mail");
}
