"use server";

import { type ActionResult, toActionResult } from "@/lib/api/action-result";
import { apiFetch } from "@/lib/api/client";

export interface JoinToken {
  token: string;
  label: string;
  expiresAt: string;
  apiUrl: string;
  /** With a DNS provider: the name the control plane makes for it. */
  dnsName: string | null;
}

/**
 * A one-time token for a new server to join this deployment; [rebuild], for
 * the existing server of that name, reinstalled.
 */
export async function mintJoinToken(
  label: string,
  rebuild = false,
): Promise<ActionResult<JoinToken>> {
  return toActionResult(
    apiFetch<{
      token: string;
      label: string;
      expires_at: string;
      api_url: string;
      dns_name?: string | null;
    }>("/v1/admin/nodes/enrollment-tokens", {
      method: "POST",
      body: { label, rebuild },
    }).then((body) => ({
      token: body.token,
      label: body.label,
      expiresAt: body.expires_at,
      apiUrl: body.api_url,
      dnsName: body.dns_name ?? null,
    })),
  );
}
