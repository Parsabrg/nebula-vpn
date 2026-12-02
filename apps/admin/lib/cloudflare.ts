import "server-only";
import { apiFetch } from "@/lib/api/client";

/** Which Cloudflare token the control plane uses, never the token itself. */
export interface CloudflareTokenState {
  /** "panel": saved here; "installer": the server's file; null: none. */
  source: "panel" | "installer" | null;
  /** Whether this server can encrypt a token (its settings key exists). */
  key_ready: boolean;
}

export async function getCloudflareToken(): Promise<CloudflareTokenState> {
  return apiFetch<CloudflareTokenState>("/v1/admin/dns-records/token");
}
