"use server";

import { type ActionResult, toActionResult } from "@/lib/api/action-result";
import { apiFetch } from "@/lib/api/client";
import {
  getVpnServerHealth,
  getVpnServerXrayHealth,
  type VpnServerHealthItem,
  type VpnServerXrayHealthItem,
} from "@/lib/topology";

export type ServerState = "active" | "maintenance" | "disabled";

/** Put a server into service, into maintenance, or out of it. */
export async function setServerState(
  serverId: string,
  state: ServerState,
): Promise<ActionResult<ServerState>> {
  return toActionResult(
    apiFetch<{ state: ServerState }>(
      `/v1/admin/vpn-servers/${encodeURIComponent(serverId)}/state`,
      { method: "POST", body: { state } },
    ).then((body) => body.state),
  );
}

export interface ReconciliationCounts {
  checked: number;
  inSync: number;
  repaired: number;
  repairFailed: number;
  ambiguous: number;
  errored: number;
}

export interface ReconcileNowResult {
  wireguard: ReconciliationCounts;
  xray: ReconciliationCounts;
}

interface ReconciliationCountsBody {
  checked: number;
  in_sync: number;
  repaired: number;
  repair_failed: number;
  ambiguous: number;
  errored: number;
}

function toCounts(body: ReconciliationCountsBody): ReconciliationCounts {
  return {
    checked: body.checked,
    inSync: body.in_sync,
    repaired: body.repaired,
    repairFailed: body.repair_failed,
    ambiguous: body.ambiguous,
    errored: body.errored,
  };
}

/** The scheduled reconciliation, now: everything, or one credential. */
export async function reconcileNow(
  targetId?: string,
): Promise<ActionResult<ReconcileNowResult>> {
  return toActionResult(
    apiFetch<{
      wireguard: ReconciliationCountsBody;
      xray: ReconciliationCountsBody;
    }>("/v1/admin/reconciliation/run", {
      method: "POST",
      body: targetId ? { target_id: targetId } : {},
    }).then((body) => ({
      wireguard: toCounts(body.wireguard),
      xray: toCounts(body.xray),
    })),
  );
}

/**
 * The name the app shows for a server, and the country it shows a flag for
 * (a two-letter code; "" for none, left out to keep it). Its code stays.
 */
export async function renameServer(
  serverId: string,
  displayName: string,
  country?: string,
): Promise<ActionResult<string>> {
  return toActionResult(
    apiFetch<{ display_name: string }>(
      `/v1/admin/vpn-servers/${encodeURIComponent(serverId)}/name`,
      {
        method: "POST",
        body: {
          display_name: displayName,
          ...(country === undefined ? {} : { country }),
        },
      },
    ).then((body) => body.display_name),
  );
}

export interface LiveServerHealth {
  health: VpnServerHealthItem[];
  xray: VpnServerXrayHealthItem[];
}

/** Every server's agent, asked now (Server health fills its cards with it). */
export async function loadServerHealth(): Promise<
  ActionResult<LiveServerHealth>
> {
  return toActionResult(
    Promise.all([getVpnServerHealth(), getVpnServerXrayHealth()]).then(
      ([health, xray]) => ({ health, xray }),
    ),
  );
}

export interface DnsTunnelRecord {
  name: string;
  type: string;
  value: string;
}

export interface DnsTunnelCheck {
  key: string;
  ok: boolean;
  detail: string;
}

export interface DnsTunnelStatus {
  serverIp: string | null;
  records: DnsTunnelRecord[];
  checks: DnsTunnelCheck[];
}

/** The DNS tunnel's engines, in the order the panel and the app show them. */
export const DNS_TUNNEL_ENGINES = ["cottendns", "stormdns", "soar"] as const;
export type DnsTunnelEngine = (typeof DNS_TUNNEL_ENGINES)[number];

/** A server's names for one DNS tunnel engine; none turns that tunnel off. */
export async function setDnsTunnel(
  serverId: string,
  domains: string[],
  engine: DnsTunnelEngine = "cottendns",
): Promise<ActionResult<{ domains: string[]; applied: boolean }>> {
  return toActionResult(
    apiFetch<{ domains: string[]; applied: boolean }>(
      `/v1/admin/dns-tunnels/${encodeURIComponent(serverId)}`,
      { method: "POST", body: { domains, engine } },
    ),
  );
}

/** The records a server's DNS tunnel needs at the DNS provider, and whether they work. */
export async function checkDnsTunnel(
  serverId: string,
  engine: DnsTunnelEngine = "cottendns",
): Promise<ActionResult<DnsTunnelStatus>> {
  return toActionResult(
    apiFetch<{
      server_ip: string | null;
      records: DnsTunnelRecord[];
      checks: DnsTunnelCheck[];
    }>(
      `/v1/admin/dns-tunnels/${encodeURIComponent(serverId)}/check?engine=${engine}`,
    ).then(
      (body) => ({
        serverIp: body.server_ip,
        records: body.records,
        checks: body.checks,
      }),
    ),
  );
}

export type DnsRecordStatus = {
  name: string;
  type: string;
  value: string;
  purpose: "control-plane" | "server" | "cdn" | "dns-tunnel" | "mail";
  proxied: boolean;
  ok: boolean;
  found: string[];
  detail: string;
};

export type DnsRecordsReport = {
  /** "cloudflare" when the control plane can make the records itself. */
  provider: string | null;
  items: DnsRecordStatus[];
};

export type DnsRecordApplied = {
  name: string;
  type: string;
  change: "created" | "updated" | null;
  detail: string;
  /** False when Cloudflare refused it, or it could not be done. */
  ok: boolean;
};

/** Every DNS record the deployment needs, looked up live. */
export async function checkDnsRecords(): Promise<
  ActionResult<DnsRecordsReport>
> {
  return toActionResult(
    apiFetch<DnsRecordsReport>("/v1/admin/dns-records").then((body) => ({
      provider: body.provider ?? null,
      items: body.items,
    })),
  );
}

/** Makes the missing and wrong records at Cloudflare, then looks again. */
export async function applyDnsRecords(): Promise<
  ActionResult<DnsRecordsReport & { applied: DnsRecordApplied[] }>
> {
  return toActionResult(
    apiFetch<DnsRecordsReport & { applied: DnsRecordApplied[] }>(
      "/v1/admin/dns-records/apply",
      { method: "POST", body: {} },
    ),
  );
}
