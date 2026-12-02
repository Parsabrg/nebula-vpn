"use server";

import { type ActionResult, toActionResult } from "@/lib/api/action-result";
import { apiFetch } from "@/lib/api/client";
import { ApiError } from "@/lib/api/http-error";

export interface BackupChoice {
  offsite: boolean;
  bucket: string;
  endpoint: string;
  key_id: string;
  /** Empty: keep the saved one. */
  secret: string;
}

/** What the API refuses, in words an admin can act on. */
const REASONS: Record<string, string> = {
  bucket_invalid:
    "The bucket name is 3 to 63 lowercase letters, digits, dots or dashes.",
  endpoint_invalid:
    "The endpoint is an https:// address with no path, e.g. https://s3.eu-central-003.backblazeb2.com.",
  key_id_invalid: "The key ID has no spaces, as shown by your provider.",
  secret_invalid: "The secret key has no spaces or line breaks.",
  secret_required: "Enter the secret key: none is saved for this key ID yet.",
  settings_key_missing:
    "This server has no key to encrypt the secret with. Run sudo ./install.sh once more, then save again.",
};

async function explained(
  promise: Promise<unknown>,
): Promise<ActionResult<null>> {
  try {
    await promise;
    return { ok: true, data: null };
  } catch (error) {
    const reason =
      error instanceof ApiError && error.code ? REASONS[error.code] : undefined;
    if (reason !== undefined) {
      return { ok: false, code: "conflict", message: reason };
    }
    return toActionResult(Promise.reject(error));
  }
}

export async function saveBackups(
  choice: BackupChoice,
): Promise<ActionResult<null>> {
  return explained(
    apiFetch<null>("/v1/admin/backups", { method: "POST", body: choice }),
  );
}

/** Back to the installer's settings; the saved secret key is deleted. */
export async function resetBackups(): Promise<ActionResult<null>> {
  return explained(
    apiFetch<null>("/v1/admin/backups/reset", { method: "POST", body: {} }),
  );
}
