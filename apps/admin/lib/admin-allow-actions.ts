"use server";

import { type ActionResult, toActionResult } from "@/lib/api/action-result";
import { apiFetch } from "@/lib/api/client";
import { ApiError } from "@/lib/api/http-error";

/** Sent to the first server, which reloads nginx with it in a moment. */
export async function saveAdminAllow(
  allow: string,
): Promise<ActionResult<{ job: string }>> {
  try {
    return {
      ok: true,
      data: await apiFetch<{ job: string }>("/v1/admin/admin-allow", {
        method: "POST",
        body: { allow },
      }),
    };
  } catch (error) {
    // What was refused (a list without this browser's address, an entry
    // that is not one) is something the admin can act on.
    if (
      error instanceof ApiError &&
      error.code &&
      [409, 422, 502, 503].includes(error.status)
    ) {
      return { ok: false, code: "conflict", message: error.code };
    }
    return toActionResult(Promise.reject(error));
  }
}
