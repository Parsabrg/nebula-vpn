import "server-only";
import { apiFetch } from "@/lib/api/client";

/** The CDN routes as the API serves them (snake_case from the API). */
export interface CdnSettings {
  cdn_hosts: string[];
  other_cdn_hosts: string[];
  cdn_ech: string;
  cdn_servers: string[];
  /** What apps try first: the server's own address, or the CDN. */
  route_order: "direct" | "cdn";
  /** Per field: "saved" in the panel, or "environment" (compose.env). */
  sources: Record<string, "saved" | "environment">;
  /** Where a CDN sends requests on this server; null before a server exists. */
  origin: string | null;
  xhttp_path: string;
  server_codes: string[];
}

export async function getCdnSettings(): Promise<CdnSettings> {
  return apiFetch<CdnSettings>("/v1/admin/cdn");
}
