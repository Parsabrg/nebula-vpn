import Link from "next/link";
import { Suspense } from "react";
import { listPendingAccountRequests } from "@/lib/account-requests";
import {
  attentionItems,
  groupAttention,
  needsAttentionEnabled,
  type AttentionItem,
} from "@/lib/attention";
import { listEmailDeliveries } from "@/lib/email-deliveries";
import { getSecurityStatus } from "@/lib/security";
import { getVpnServerHealth, listVpnServers } from "@/lib/topology";
import { getDailyTraffic, getOnlineNow } from "@/lib/traffic";
import { listUsers } from "@/lib/users";
import { StatTile } from "@/components/stat-tile";
import { TrafficChart } from "@/components/traffic-chart";

/** The card's sources, each allowed to fail without taking the page down. */
export async function loadAttention(): Promise<AttentionItem[] | null> {
  const [health, checks, failed] = await Promise.allSettled([
    getVpnServerHealth(),
    getSecurityStatus(),
    listEmailDeliveries({ state: "failed", limit: 1 }),
  ]);
  if (
    health.status === "rejected" &&
    checks.status === "rejected" &&
    failed.status === "rejected"
  ) {
    return null;
  }
  const items = attentionItems(
    health.status === "fulfilled" ? health.value : [],
    checks.status === "fulfilled" ? checks.value : [],
    failed.status === "fulfilled" ? failed.value.total : 0,
  );
  // Said, or a check that failed reads as "Nothing needs attention".
  for (const [result, where, href] of [
    [health, "Servers", "/server-health"],
    [checks, "Security", "/security"],
    [failed, "Email", "/email-deliveries"],
  ] as const) {
    if (result.status === "rejected") {
      items.push({
        text: `${where} could not be checked`,
        href,
        where,
        tone: "warning",
      });
    }
  }
  return items;
}

/** The servers tile's note, from the same checks as Needs attention. */
async function ServersTile({
  count,
  attention,
}: {
  count: number;
  attention: Promise<AttentionItem[] | null>;
}) {
  const needing =
    (await attention)?.filter((item) => item.where === "Servers").length ?? 0;
  return (
    <StatTile
      label={count === 1 ? "VPN server" : "VPN servers"}
      value={count}
      href="/server-health"
      note={
        needing > 0
          ? `${needing} ${needing === 1 ? "needs" : "need"} attention`
          : undefined
      }
    />
  );
}

const ONLINE = { label: "Online now", href: "/users?view=online" };

/** Read when the page opens and never saved. A server nobody could read is
 * said, so its people do not look like they are offline. */
export async function OnlineTile() {
  const now = await getOnlineNow().catch(() => null);
  if (now === null) {
    return <StatTile {...ONLINE} value="?" note="Could not be read" />;
  }
  const [first, ...more] = now.unreadServers;
  return (
    <StatTile
      {...ONLINE}
      value={now.online}
      note={
        first === undefined
          ? undefined
          : `Without ${more.length > 0 ? `${more.length + 1} servers` : first}: not read lately`
      }
    />
  );
}

export async function TrafficCard() {
  const data = await getDailyTraffic().catch(() => null);
  return (
    <section className="status-card" aria-labelledby="traffic-title">
      <h2 id="traffic-title">Traffic per day</h2>
      {data === null ? (
        <p>Traffic could not be loaded. Reload the page to try again.</p>
      ) : !data.enabled ? (
        <p>
          Off: no daily totals are kept.{" "}
          <Link href="/settings#daily-traffic">Turn it on in Settings</Link>
        </p>
      ) : data.items.length === 0 ? (
        <p>Nothing yet. The first figures appear within a minute.</p>
      ) : (
        <TrafficChart data={data} />
      )}
    </section>
  );
}

async function AttentionCard({
  attention,
}: {
  attention: Promise<AttentionItem[] | null>;
}) {
  const items = await attention;
  if (items === null) return null;
  const groups = groupAttention(items);
  return (
    <section
      className="status-card attention"
      aria-labelledby="attention-title"
    >
      <h2 id="attention-title">Needs attention</h2>
      <p className="status-card__desc">
        Collected from the Servers, Security and Email pages, where each one is
        fixed.
      </p>
      {groups.length === 0 ? (
        <p>Nothing needs attention.</p>
      ) : (
        <ul className="attention-list">
          {groups.map((group) => (
            <li key={group.key}>
              <div className="attention-list__what">
                {group.names.length === 0 ? (
                  <strong>
                    {group.text}
                    <span className="attention-list__where">{group.where}</span>
                  </strong>
                ) : (
                  <details>
                    <summary>
                      {group.text}
                      <span className="attention-list__where">
                        {group.where}
                      </span>
                    </summary>
                    <ul>
                      {group.names.map((name) => (
                        <li key={name}>{name}</li>
                      ))}
                    </ul>
                  </details>
                )}
              </div>
              <Link
                className="button button--small"
                href={group.href}
                aria-label={`Open ${group.where}: ${group.text}`}
              >
                Open
              </Link>
            </li>
          ))}
        </ul>
      )}
    </section>
  );
}

export default async function OverviewPage() {
  const showAttention = needsAttentionEnabled();
  // Not awaited: it waits on every server, the slowest included. The page
  // shows at once and the two parts that need it stream in.
  const attention = showAttention ? loadAttention() : Promise.resolve(null);
  const [pendingRequests, totalUsers, activeUsers, servers] = await Promise.all(
    [
      listPendingAccountRequests(),
      listUsers({ limit: 1 }),
      listUsers({ state: "active", limit: 1 }),
      listVpnServers(),
    ],
  );
  const serversTile = (
    <StatTile
      label={servers.length === 1 ? "VPN server" : "VPN servers"}
      value={servers.length}
      href="/server-health"
    />
  );

  return (
    <>
      <section className="page-heading" aria-labelledby="overview-title">
        <h1 id="overview-title">Overview</h1>
        <p>Current state of account requests, users, and VPN capacity.</p>
      </section>

      <section className="status-grid" aria-label="Administration summary">
        <StatTile
          label={
            pendingRequests.length === 1
              ? "Pending request"
              : "Pending requests"
          }
          value={pendingRequests.length}
          href="/requests"
          note={
            pendingRequests.length > 0 ? "Waiting for a decision" : undefined
          }
        />
        <StatTile
          label={activeUsers.total === 1 ? "Active user" : "Active users"}
          value={activeUsers.total}
          href="/users?state=active"
        />
        <StatTile
          label={totalUsers.total === 1 ? "User in total" : "Users in total"}
          value={totalUsers.total}
          href="/users"
        />
        <Suspense fallback={<StatTile {...ONLINE} value="…" />}>
          <OnlineTile />
        </Suspense>
        <Suspense fallback={serversTile}>
          <ServersTile count={servers.length} attention={attention} />
        </Suspense>
      </section>

      {showAttention ? (
        <Suspense
          fallback={
            <section
              className="status-card attention loading-card"
              aria-labelledby="attention-title"
              aria-busy="true"
            >
              <h2 id="attention-title">Needs attention</h2>
              <p role="status">Asking the servers…</p>
            </section>
          }
        >
          <AttentionCard attention={attention} />
        </Suspense>
      ) : null}

      <Suspense
        fallback={
          <section
            className="status-card loading-card"
            aria-labelledby="traffic-title"
            aria-busy="true"
          >
            <h2 id="traffic-title">Traffic per day</h2>
            <p role="status">Loading…</p>
          </section>
        }
      >
        <TrafficCard />
      </Suspense>
    </>
  );
}
