"use server";

import { type ActionResult, toActionResult } from "@/lib/api/action-result";
import { apiFetch } from "@/lib/api/client";
import { ApiError } from "@/lib/api/http-error";

export interface AlertChoice {
  /** An address, or "off". */
  alert_email: string;
  /** GB a day in and out of one server; 0 is off. */
  traffic_gb_per_day: number;
}

export async function saveAlerts(
  choice: AlertChoice,
): Promise<ActionResult<null>> {
  try {
    await apiFetch<null>("/v1/admin/alerts", { method: "POST", body: choice });
    return { ok: true, data: null };
  } catch (error) {
    if (error instanceof ApiError && error.code === "alert_email_invalid") {
      return {
        ok: false,
        code: "conflict",
        message: "Enter one email address, or turn email alerts off.",
      };
    }
    return toActionResult(Promise.reject(error));
  }
}
