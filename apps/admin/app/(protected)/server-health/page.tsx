import type { Metadata } from "next";
import Link from "next/link";
import {
  getTrafficSummary,
  getVpnServerReconciliation,
  listDnsTunnels,
  listVpnServers,
  listReconciliationHistory,
} from "@/lib/topology";
import { ReconcileNowControl } from "@/components/reconcile-now-control";
import {
  ReconciliationSummary,
  ServerCheckedText,
  ServerHealthLive,
  ServerHealthSummary,
} from "@/components/server-health-live";
import { DataTable } from "@/components/data-table";
import { EmptyState } from "@/components/empty-state";
import { FilterBar } from "@/components/filter-bar";
import { PaginationControls } from "@/components/pagination-controls";
import { label } from "@/lib/labels";
import { ServerManage } from "@/components/server-manage";

export const metadata: Metadata = {
  title: "Servers",
};

const OUTCOMES: Record<string, string> = {
  in_sync: "In sync",
  drift_detected: "Difference found",
  repair_requested: "Repair requested",
  repair_succeeded: "Repair succeeded",
  repair_failed: "Repair failed",
  ambiguous: "Unclear",
};

const TRAFFIC_ENGINES = new Map([
  ["wireguard", "WireGuard"],
  ["xray", "Xray"],
  ["hysteria2", "Hysteria2"],
]);

interface HistorySearchParams {
  server_id?: string;
  target_id?: string;
  outcome?: string;
  offset?: string;
}

/** "3 min ago" against [now], with the exact time on hover. */
function Ago({ at, now }: { at: string; now: number }) {
  const seconds = Math.max(0, (now - new Date(at).getTime()) / 1000);
  const text =
    seconds < 90
      ? "just now"
      : seconds < 5400
        ? `${Math.round(seconds / 60)} min ago`
        : seconds < 172800
          ? `${Math.round(seconds / 3600)} h ago`
          : `${Math.round(seconds / 86400)} days ago`;
  return (
    <time dateTime={at} title={new Date(at).toISOString()}>
      {text}
    </time>
  );
}

/** "1.2 GB" to read, the exact byte count on hover: totals can pass the
    range a JavaScript number holds exactly, so the exact one is kept. */
function Bytes({ value }: { value: string }) {
  const exact = BigInt(value);
  const units = ["B", "KB", "MB", "GB", "TB", "PB", "EB", "ZB"];
  let unit = 0;
  while (unit < units.length - 1 && exact >= 1024n ** BigInt(unit + 1)) {
    unit += 1;
  }
  const shown =
    unit === 0
      ? `${exact} B`
      : `${(Number(exact / 1024n ** BigInt(unit - 1)) / 1024).toFixed(1)} ${units[unit]}`;
  return <span title={`${exact.toLocaleString("en-US")} bytes`}>{shown}</span>;
}

// One card per server rather than five wide tables of the same servers, and
// a sentence where a table of zeros said nothing.
export default async function ServerHealthPage({
  searchParams,
}: {
  searchParams: Promise<HistorySearchParams>;
}) {
  const params = await searchParams;
  // Read once per render, so every "ago" on the page agrees.
  // eslint-disable-next-line react-hooks/purity -- a server render, once per request
  const now = Date.now();
  const parsedOffset = Number(params.offset ?? 0);
  const offset = Number.isFinite(parsedOffset)
    ? Math.max(0, Math.floor(parsedOffset))
    : 0;
  const filterValues = {
    server_id: params.server_id,
    target_id: params.target_id,
    outcome: params.outcome,
  };
  // The agents' own answers are not awaited here: they come from the
  // servers, and the slowest can take seconds. ServerHealthLive asks for
  // them once the page is on screen.
  const [servers, reconciliation, history, traffic, dnsTunnels] =
    await Promise.all([
      listVpnServers(),
      getVpnServerReconciliation(),
      listReconciliationHistory({
        ...(params.server_id ? { serverId: params.server_id } : {}),
        ...(params.target_id ? { targetId: params.target_id } : {}),
        ...(params.outcome ? { outcome: params.outcome } : {}),
        offset,
        limit: 25,
      }),
      getTrafficSummary(),
      // A deployment from before DNS tunnels were set here answers 404.
      listDnsTunnels().catch(
        () => ({}) as Record<string, Record<string, string[]>>,
      ),
    ]);
  const outstanding = reconciliation.reduce(
    (sum, entry) =>
      sum +
      entry.pendingProvisions +
      entry.pendingRevocations +
      entry.failedRecords,
    0,
  );

  return (
    <ServerHealthLive>
      <section
        className="page-heading page-heading--actions"
        aria-labelledby="server-health-title"
      >
        <div>
          <h1 id="server-health-title">Servers</h1>
          <p>Each server, whether it works, and what it has carried.</p>
        </div>
        <div className="page-heading__actions">
          <Link className="button button--primary" href="/server-health/add">
            <span className="icon" aria-hidden="true">
              add
            </span>
            Add server
          </Link>
        </div>
      </section>

      <div className="columns">
        <div>
          {servers.length === 0 ? (
            <EmptyState title="No servers yet">
              <p>
                A server appears here once its agent has connected to Nebula.
              </p>
            </EmptyState>
          ) : (
            <section className="status-card" aria-labelledby="servers-title">
              <h2 id="servers-title">All servers</h2>
              <DataTable
                caption="Servers"
                wide
                phone={{ side: 1, hide: [3, 4], labelled: [2] }}
                headers={[
                  "Server",
                  "State",
                  "Health",
                  "Device limit",
                  "Checked",
                  "",
                ]}
                emptyMessage="No servers yet."
                rows={servers.map((server) => ({
                  key: server.id,
                  cells: [
                    <span key="name" className="cell-stack">
                      <strong>{server.displayName}</strong>
                      <span className="muted">{server.code}</span>
                    </span>,
                    <span
                      key="state"
                      className={`badge badge--${server.state}`}
                      title={
                        server.relayOnly && server.state === "disabled"
                          ? "Not an exit any more, and still forwarding for a relay."
                          : undefined
                      }
                    >
                      {server.relayOnly && server.state === "disabled"
                        ? "Disabled (relay only)"
                        : label(server.state)}
                    </span>,
                    <ServerHealthSummary key="health" serverId={server.id} />,
                    <span key="devices" className="numeric">
                      {server.maximumDevices}
                    </span>,
                    <ServerCheckedText key="checked" serverId={server.id} />,
                    <span key="manage" className="button-row">
                      {/* Keyed by what is saved: Save must never put back what
                      someone else has changed since. */}
                      <ServerManage
                        key={JSON.stringify([
                          server.displayName,
                          server.country,
                          server.state,
                          dnsTunnels[server.id],
                        ])}
                        serverId={server.id}
                        code={server.code}
                        name={server.displayName}
                        country={server.country}
                        state={server.state}
                        dnsTunnels={dnsTunnels[server.id] ?? {}}
                      />
                      <Link
                        className="button button--small"
                        href={`/server-health/protocols?server=${encodeURIComponent(server.id)}`}
                      >
                        Protocols
                      </Link>
                    </span>,
                  ],
                }))}
              />
            </section>
          )}
        </div>
        <div>
          <section
            className="status-card"
            aria-labelledby="traffic-summary-title"
          >
            <h2 id="traffic-summary-title">Traffic by engine</h2>
            <p className="status-card__desc">
              Totals since install, from the servers&apos; own counters.
            </p>
            <DataTable
              caption="Traffic by engine"
              headers={["Engine", "Received", "Sent", "Total", "Last counted"]}
              emptyMessage="No traffic has been counted yet."
              rows={traffic.map((item) => ({
                key: item.protocol,
                cells: [
                  TRAFFIC_ENGINES.get(item.protocol) ?? item.protocol,
                  <Bytes key="rx" value={item.rxBytes} />,
                  <Bytes key="tx" value={item.txBytes} />,
                  <Bytes key="total" value={item.totalBytes} />,
                  item.newestCollectedAt === null ? (
                    "Unknown"
                  ) : (
                    <Ago key="sample" at={item.newestCollectedAt} now={now} />
                  ),
                ],
              }))}
            />
          </section>

          <section
            className="status-card"
            aria-labelledby="reconciliation-title"
          >
            <div className="status-card__head">
              <h2 id="reconciliation-title">Key check</h2>
              <ReconcileNowControl />
            </div>
            <p className="status-card__desc">
              Compares every user&apos;s keys here with those on the servers,
              every 15 minutes.
            </p>
            <p
              className={`notice ${outstanding > 0 ? "notice--warning" : "notice--info"}`}
              role="status"
            >
              <ReconciliationSummary outstanding={outstanding} />
            </p>
            {outstanding > 0 ? (
              <DataTable
                caption="Records not yet in sync"
                headers={[
                  "Server",
                  "Waiting to add",
                  "Waiting to remove",
                  "Failed",
                ]}
                emptyMessage="No VPN servers are configured."
                rows={reconciliation.map((entry) => ({
                  key: entry.serverId,
                  cells: [
                    entry.code,
                    entry.pendingProvisions,
                    entry.pendingRevocations,
                    entry.failedRecords,
                  ],
                }))}
              />
            ) : null}
          </section>
        </div>
      </div>

      <details
        className="history"
        open={Boolean(params.server_id || params.target_id || params.outcome)}
      >
        <summary id="reconciliation-history-title">
          Past key checks ({history.total})
        </summary>
        <FilterBar
          fields={[
            {
              name: "server_id",
              label: "Server",
              type: "select",
              options: servers.map((server) => ({
                value: server.id,
                label: server.code,
              })),
            },
            {
              name: "outcome",
              label: "Outcome",
              type: "select",
              options: Object.entries(OUTCOMES).map(([value, label]) => ({
                value,
                label,
              })),
            },
            { name: "target_id", label: "Target ID", type: "text" },
          ]}
          values={filterValues}
        />
        <DataTable
          caption="Past key checks"
          headers={[
            "Checked",
            "Server",
            "Target",
            "Expected version",
            "Version found",
            "Outcome",
            "Error code",
            "Action",
          ]}
          emptyMessage="No key checks match these filters."
          rows={history.items.map((item) => ({
            key: item.id,
            cells: [
              <Ago key="time" at={item.checkedAt} now={now} />,
              item.serverCode,
              <Link
                key="target"
                href={`/server-health?${new URLSearchParams({ server_id: item.serverId, target_id: item.targetId })}`}
              >
                {item.targetKind} ({item.targetId})
              </Link>,
              item.desiredGeneration,
              item.observedGeneration ?? "Unknown",
              OUTCOMES[item.outcome] ?? item.outcome,
              item.errorCode ?? "—",
              // Only where an operator has something to act on.
              item.outcome === "ambiguous" ||
              item.outcome === "repair_failed" ? (
                <ReconcileNowControl key="action" targetId={item.targetId} />
              ) : (
                ""
              ),
            ],
          }))}
        />
        <PaginationControls
          total={history.total}
          limit={history.limit}
          offset={history.offset}
          basePath="/server-health"
          searchParams={filterValues}
        />
      </details>
    </ServerHealthLive>
  );
}
