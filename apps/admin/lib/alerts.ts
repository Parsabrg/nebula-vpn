import "server-only";
import { apiFetch } from "@/lib/api/client";

/** Null fields: the installer's value is in use. */
export interface AlertSettings {
  alert_email: string | null;
  traffic_gb_per_day: number | null;
}

export async function getAlertSettings(): Promise<AlertSettings> {
  return apiFetch<AlertSettings>("/v1/admin/alerts");
}
