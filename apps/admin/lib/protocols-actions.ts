"use server";

import { type ActionResult, toActionResult } from "@/lib/api/action-result";
import { apiFetch } from "@/lib/api/client";
import { ApiError } from "@/lib/api/http-error";

export interface ProtocolsChoice {
  /** The protocols to have on, each with its port; the rest go off. */
  protocols: Record<string, number>;
  wg_port: number;
  hop: string;
  /** Sent only when changed: post-quantum key exchange in nginx. */
  tls_pq?: "auto" | "on" | "off";
  /** Sent only when changed: TCP congestion control. */
  bbr?: "on" | "off";
}

/** What the API answers when it cannot make a change. */
const REASONS: Record<string, string> = {
  server_unreachable:
    "The server did not answer. Check it is up under Server health, then try again.",
  agent_too_old:
    "This server's agent is older than this panel. Update the server (sudo ./install.sh --update), then try again.",
  no_dns_provider:
    "Save a Cloudflare token first, under Server health, DNS records.",
  grpc_port_moved:
    "The CDN needs gRPC on port 8447. Move it back in the table above, then try again.",
  cloudflare_unreachable: "Cloudflare did not answer. Try again in a minute.",
};

/** Sent to the server, whose installer makes the change in a few minutes. */
export async function setServerProtocols(
  serverId: string,
  choice: ProtocolsChoice,
): Promise<ActionResult<{ job: string }>> {
  return send(serverId, "protocols", choice);
}

/** A joined server's resolver upstreams, by address; root restarts it. */
export async function setServerDnsUpstreams(
  serverId: string,
  upstreams: string[],
): Promise<ActionResult<{ job: string }>> {
  return send(serverId, "dns-upstreams", { upstreams });
}

/** A joined server's own name at Cloudflare, made and served, or withdrawn. */
export async function setServerCdn(
  serverId: string,
  on: boolean,
): Promise<ActionResult<{ job: string }>> {
  return send(serverId, "cdn", { on });
}

async function send(
  serverId: string,
  path: string,
  body: object,
): Promise<ActionResult<{ job: string }>> {
  try {
    return {
      ok: true,
      data: await apiFetch<{ job: string }>(
        `/v1/admin/vpn-servers/${encodeURIComponent(serverId)}/${path}`,
        { method: "POST", body },
      ),
    };
  } catch (error) {
    // The server says what it refused (a port in use, two on one port):
    // the admin can act on that, not on "Something went wrong".
    if (
      error instanceof ApiError &&
      error.code &&
      [409, 422, 502, 503].includes(error.status)
    ) {
      return {
        ok: false,
        code: "conflict",
        message: REASONS[error.code] ?? error.code,
      };
    }
    return toActionResult(Promise.reject(error));
  }
}
