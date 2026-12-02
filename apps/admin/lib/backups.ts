import "server-only";
import { apiFetch } from "@/lib/api/client";

/** Off-site backups as the API serves them (snake_case). */
export interface BackupSettings {
  /** False: the installer's settings are in use. */
  saved: boolean;
  offsite: boolean | null;
  bucket: string;
  endpoint: string;
  key_id: string;
  secret_saved: boolean;
  /** Whether this server can encrypt a key (its settings key exists). */
  key_ready: boolean;
  last_backup: string | null;
  last_offsite: string | null;
}

export async function getBackupSettings(): Promise<BackupSettings> {
  return apiFetch<BackupSettings>("/v1/admin/backups");
}
