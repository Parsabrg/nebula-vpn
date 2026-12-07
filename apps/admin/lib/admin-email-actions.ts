"use server";

import { type ActionResult, toActionResult } from "@/lib/api/action-result";
import { apiFetch } from "@/lib/api/client";
import { ApiError } from "@/lib/api/http-error";

export interface ServerOutcome {
  server_code: string;
  /** sent, busy, unreachable, too_old, or what the server refused. */
  outcome: string;
}

/** Saved, then sent to every running server's certbot. */
export async function saveAdminEmail(
  email: string,
): Promise<ActionResult<{ servers: ServerOutcome[] }>> {
  try {
    return {
      ok: true,
      data: await apiFetch<{ servers: ServerOutcome[] }>(
        "/v1/admin/admin-email",
        { method: "POST", body: { email } },
      ),
    };
  } catch (error) {
    if (error instanceof ApiError && error.code === "admin_email_invalid") {
      return {
        ok: false,
        code: "conflict",
        message: "Enter one email address, such as ops@example.com.",
      };
    }
    return toActionResult(Promise.reject(error));
  }
}
