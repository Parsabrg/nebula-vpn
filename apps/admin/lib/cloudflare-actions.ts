"use server";

import { type ActionResult, toActionResult } from "@/lib/api/action-result";
import { apiFetch } from "@/lib/api/client";
import { ApiError } from "@/lib/api/http-error";

/** What the API refuses, in words an admin can act on. */
const REASONS: Record<string, string> = {
  token_rejected:
    "Cloudflare refused this token. Check it was copied whole and has Zone: Read on the domain.",
  token_sees_no_zone:
    "This token works but sees no domain. Give it Zone: Read on the domain this deployment uses.",
  settings_key_missing:
    "This server has no key to encrypt the token with. Run sudo ./install.sh once more, then save again.",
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

/** Tried at Cloudflare, then saved; answers the domains it can manage. */
export async function saveCloudflareToken(
  token: string,
): Promise<ActionResult<{ zones: string[] }>> {
  return explained(
    apiFetch<{ zones: string[] }>("/v1/admin/dns-records/token", {
      method: "POST",
      body: { token: token.trim() },
    }),
  );
}

/** Back to the installer's token, if there is one; the saved one is deleted. */
export async function resetCloudflareToken(): Promise<ActionResult<null>> {
  return explained(
    apiFetch<null>("/v1/admin/dns-records/token/reset", {
      method: "POST",
      body: {},
    }).then(() => null),
  );
}
