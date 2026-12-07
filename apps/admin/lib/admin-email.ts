import "server-only";
import { apiFetch } from "@/lib/api/client";

export interface AdminEmail {
  /** Null: not recorded yet. */
  email: string | null;
}

export async function getAdminEmail(): Promise<AdminEmail> {
  return apiFetch<AdminEmail>("/v1/admin/admin-email");
}
