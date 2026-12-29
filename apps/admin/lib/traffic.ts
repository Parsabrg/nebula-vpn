import "server-only";
import { apiFetch } from "@/lib/api/client";
import type { DailyTraffic } from "./traffic-days";

export interface OnlineNow {
  online: number;
  /** Servers not read lately: people on them are not in the number. */
  unreadServers: string[];
}

export async function getOnlineNow(): Promise<OnlineNow> {
  const body = await apiFetch<{ online: number; unread_servers: string[] }>(
    "/v1/admin/traffic/online",
  );
  return { online: body.online, unreadServers: body.unread_servers };
}

/** Every day kept, so the card can change its period without asking again. */
export async function getDailyTraffic(): Promise<DailyTraffic> {
  const body = await apiFetch<{
    enabled: boolean;
    today: string;
    servers: { id: string; name: string }[];
    items: {
      day: string;
      server_id: string;
      received_bytes: number;
      sent_bytes: number;
    }[];
  }>("/v1/admin/traffic/daily", { searchParams: { days: "90" } });
  return {
    enabled: body.enabled,
    today: body.today,
    servers: body.servers,
    items: body.items.map((item) => ({
      day: item.day,
      serverId: item.server_id,
      // The API counts from the server's side.
      uploaded: item.received_bytes,
      downloaded: item.sent_bytes,
    })),
  };
}
