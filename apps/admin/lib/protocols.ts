import "server-only";
import { apiFetch } from "@/lib/api/client";

export interface ServerProtocol {
  name: string;
  enabled: boolean;
  port: number;
  /** Why its port cannot be changed here, or null. */
  port_fixed: string | null;
}

export interface ServerProtocols {
  server_code: string;
  protocols: ServerProtocol[];
  xhttp_port: number;
  wg_port: number;
  /** Hysteria2's port hopping range, "" for none. */
  hop: string;
  /** The change being made, or the one just finished (shown once). */
  job: { state: string; reason: string | null } | null;
  /** A joined server's resolver upstreams; null on the first server. */
  dns_upstreams: string[] | null;
}

export async function getServerProtocols(
  serverId: string,
): Promise<ServerProtocols> {
  return apiFetch<ServerProtocols>(
    `/v1/admin/vpn-servers/${encodeURIComponent(serverId)}/protocols`,
  );
}
