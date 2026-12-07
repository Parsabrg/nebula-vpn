import type { Metadata } from "next";
import Link from "next/link";
import { EmptyState } from "@/components/empty-state";
import {
  DnsUpstreamsControl,
  ProtocolsControl,
} from "@/components/protocols-control";
import { ApiError } from "@/lib/api/http-error";
import { getServerProtocols, type ServerProtocols } from "@/lib/protocols";

export const metadata: Metadata = {
  title: "Protocols",
};

const UNAVAILABLE: Record<string, string> = {
  server_unreachable:
    "The server did not answer, so its protocols cannot be read now. Check it under Server health.",
  agent_too_old:
    "This server's agent is older than this panel. Update the server (sudo ./install.sh --update) to change its protocols here.",
};

export default async function ProtocolsPage({
  searchParams,
}: {
  searchParams: Promise<{ server?: string }>;
}) {
  const { server } = await searchParams;
  let state: ServerProtocols | null = null;
  let problem = "Choose a server under Server health.";
  if (server) {
    try {
      state = await getServerProtocols(server);
    } catch (error) {
      if (!(error instanceof ApiError) || error.code === null) throw error;
      problem = UNAVAILABLE[error.code] ?? error.message;
    }
  }
  return (
    <>
      <section className="page-heading" aria-labelledby="protocols-title">
        <h1 id="protocols-title">
          Protocols{state ? ` on ${state.server_code}` : ""}
        </h1>
        <p>
          Which protocols this server offers and on which ports, and where its
          resolver asks, as the installer asks them. Owners only; the server
          applies a change itself in a few minutes.{" "}
          <Link href="/server-health">Back to Server health</Link>
        </p>
      </section>
      {state && server ? (
        <section className="status-card" aria-labelledby="protocols-list-title">
          <h2 id="protocols-list-title">Protocols and ports</h2>
          <ProtocolsControl serverId={server} initial={state} />
        </section>
      ) : null}
      {state && server ? (
        <section className="status-card" aria-labelledby="dns-upstreams-title">
          <h2 id="dns-upstreams-title">DNS upstreams</h2>
          <DnsUpstreamsControl serverId={server} initial={state} />
        </section>
      ) : null}
      {state && server ? null : (
        <EmptyState title="Protocols are not available" status="not-connected">
          <p>{problem}</p>
        </EmptyState>
      )}
    </>
  );
}
