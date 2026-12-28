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
  /**
   * Post-quantum key exchange in nginx (install.sh's NEBULA_TLS_PQ); null on
   * a server whose installer predates it.
   */
  tls_pq: TlsPq | null;
  /** Whether nginx offers X25519MLKEM768 now (auto needs OpenSSL 3.5+). */
  tls_pq_active: boolean;
  /** BBR (install.sh's NEBULA_BBR); null where the installer predates it. */
  bbr: "on" | "off" | null;
  /** Whether the server's kernel uses BBR now. */
  bbr_active: boolean;
  /**
   * A joined server's own name at Cloudflare, its backup route; null on the
   * first server, whose names are on the CDN page.
   */
  cdn: { host: string | null; ready: boolean; problem: string | null } | null;
  /** A joined server's resolver upstreams; null on the first server. */
  dns_upstreams: string[] | null;
}

export type TlsPq = "auto" | "on" | "off";

export async function getServerProtocols(
  serverId: string,
): Promise<ServerProtocols> {
  return apiFetch<ServerProtocols>(
    `/v1/admin/vpn-servers/${encodeURIComponent(serverId)}/protocols`,
  );
}
