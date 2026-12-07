import "server-only";
import { apiFetch } from "@/lib/api/client";

export interface AdminAllow {
  /** "any", or addresses and ranges separated by commas. */
  allow: string;
  /** This browser's address as the server sees it, or null. */
  your_address: string | null;
  /** The change being made, or the one just finished (shown once). */
  job: { state: string; reason: string | null } | null;
}

export async function getAdminAllow(): Promise<AdminAllow> {
  return apiFetch<AdminAllow>("/v1/admin/admin-allow");
}
