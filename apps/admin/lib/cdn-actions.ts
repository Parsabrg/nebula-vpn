"use server";

import { type ActionResult, toActionResult } from "@/lib/api/action-result";
import { apiFetch } from "@/lib/api/client";

export interface CdnChoices {
  cdn_hosts: string[];
  other_cdn_hosts: string[];
  cdn_ech: string;
  cdn_servers: string[];
  /** What apps try first: the server's own address, or the CDN. */
  route_order: "direct" | "cdn";
}

/** Save every CDN route; the API checks each name and applies them at once. */
export async function saveCdnSettings(
  choices: CdnChoices,
): Promise<ActionResult<null>> {
  return toActionResult(
    apiFetch<null>("/v1/admin/cdn", { method: "POST", body: choices }).then(
      () => null,
    ),
  );
}
