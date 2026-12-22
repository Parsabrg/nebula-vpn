"use client";

import {
  createContext,
  type ReactNode,
  useCallback,
  useContext,
  useEffect,
  useState,
} from "react";
import {
  type LiveServerHealth,
  loadServerHealth,
} from "@/lib/topology-actions";
import { endedSession } from "@/lib/end-session";

type Live =
  | { status: "checking" }
  | { status: "failed" }
  | { status: "ready"; data: LiveServerHealth; at: number };

const LiveContext = createContext<Live>({ status: "checking" });

/** How often the live checks are asked for again while the page is open. */
const REFRESH_MS = 30_000;

/**
 * The servers' own answers, fetched after the page is on screen.
 *
 * Asking every agent takes as long as the slowest one, and an agent across a
 * slow international link once took six seconds: with the page
 * waiting for it, clicks elsewhere seemed to do nothing. The page shows at
 * once; these fill in when they arrive, and again every 30 seconds while the
 * page is in view: from a forgotten tab, each request asked every server
 * again and kept the admin session from ever running out.
 */
export function ServerHealthLive({ children }: { children: ReactNode }) {
  const [live, setLive] = useState<Live>({ status: "checking" });
  const refresh = useCallback(async () => {
    try {
      const result = await loadServerHealth();
      if (endedSession(result)) return;
      setLive(
        result.ok
          ? { status: "ready", data: result.data, at: Date.now() }
          : { status: "failed" },
      );
    } catch {
      setLive({ status: "failed" });
    }
  }, []);
  useEffect(() => {
    // Fetching on mount is the point: the page is already on screen.
    // eslint-disable-next-line react-hooks/set-state-in-effect
    void refresh();
    const timer = setInterval(() => {
      if (!document.hidden) void refresh();
    }, REFRESH_MS);
    return () => clearInterval(timer);
  }, [refresh]);
  return <LiveContext value={live}>{children}</LiveContext>;
}

function useServer(serverId: string) {
  const live = useContext(LiveContext);
  if (live.status !== "ready")
    return { live, wireguard: undefined, xray: undefined };
  return {
    live,
    wireguard: live.data.health.find((item) => item.serverId === serverId),
    xray: live.data.xray.find((item) => item.serverId === serverId),
  };
}

/** The reconciliation summary, which needs to know whether any agent is
 * unreachable before it can say "All in sync". */
export function ReconciliationSummary({
  outstanding,
}: {
  outstanding: number;
}) {
  const live = useContext(LiveContext);
  if (outstanding > 0) {
    return (
      <>
        {outstanding} record{outstanding === 1 ? " is" : "s are"} waiting or
        need review.
      </>
    );
  }
  if (live.status !== "ready") return <>Checking the servers…</>;
  const unchecked = live.data.health.filter(
    (item) => item.state === "unreachable",
  ).length;
  return unchecked > 0 ? (
    <>
      Not checked:{" "}
      {unchecked === 1
        ? "one server's agent is"
        : `${unchecked} servers' agents are`}{" "}
      unreachable.
    </>
  ) : (
    <>All in sync: every credential is where it should be.</>
  );
}

type Check = "agent" | "xray" | "wireguard";
type Result = {
  tone: "active" | "failed" | "unknown";
  word: string;
  detail: string | undefined;
};

const CHECKS: readonly [Check, string][] = [
  ["agent", "Agent"],
  ["xray", "Xray"],
  ["wireguard", "WireGuard"],
];

/** One live check's answer: OK, Down or Unknown, or null when the server
 * does not run that engine. */
function checkResult(
  server: ReturnType<typeof useServer>,
  check: Check,
): Result | null {
  const { wireguard, xray } = server;
  const up: boolean | null | undefined =
    check === "agent"
      ? wireguard === undefined
        ? null
        : wireguard.state === "healthy"
      : check === "xray"
        ? xray === undefined
          ? undefined
          : xray.listenerUp
        : (wireguard?.interfaceUp ?? null);
  if (up === undefined) return null;
  const detail =
    check === "xray" && xray?.errorCode
      ? xray.errorCode
      : check === "agent"
        ? (wireguard?.agentVersion ?? undefined)
        : check === "wireguard" && wireguard?.peerCount != null
          ? `${wireguard.peerCount} peers`
          : undefined;
  return up === null
    ? { tone: "unknown", word: "Unknown", detail }
    : up
      ? { tone: "active", word: "OK", detail }
      : { tone: "failed", word: "Down", detail };
}

/** A badge for one of a server's live checks, "…" until the answer is in. */
export function ServerLiveBadge({
  serverId,
  check,
}: {
  serverId: string;
  check: Check;
}) {
  const server = useServer(serverId);
  if (server.live.status === "checking")
    return <span className="muted">…</span>;
  // Said plainly, not "Unknown": the check itself did not get through.
  if (server.live.status === "failed") {
    return <span className="muted">Could not check</span>;
  }
  const result = checkResult(server, check);
  if (!result) return <span className="muted">Not enabled</span>;
  return (
    <span className={`badge badge--${result.tone}`} title={result.detail}>
      {result.word}
    </span>
  );
}

/**
 * A server's health in one badge, the worst of its checks (Down, then
 * Unknown, then OK), which opens to each check. Three badges side by side
 * made the Servers table too wide for a laptop.
 */
export function ServerHealthSummary({ serverId }: { serverId: string }) {
  const server = useServer(serverId);
  let summary: ReactNode;
  if (server.live.status === "checking") {
    summary = <span className="muted">…</span>;
  } else if (server.live.status === "failed") {
    summary = <span className="muted">Could not check</span>;
  } else {
    const results = CHECKS.map(([check]) => checkResult(server, check)).filter(
      (result): result is Result => result !== null,
    );
    const worst =
      results.find((r) => r.tone === "failed") ??
      results.find((r) => r.tone === "unknown") ??
      results[0];
    summary = worst ? (
      <span className={`badge badge--${worst.tone}`}>{worst.word}</span>
    ) : (
      <span className="muted">Not enabled</span>
    );
  }
  return (
    <details className="health-summary">
      <summary>
        {summary}
        <span className="visually-hidden"> health, show each check</span>
      </summary>
      <dl>
        {CHECKS.map(([check, name]) => (
          <div key={check}>
            <dt>{name}</dt>
            <dd>
              <ServerLiveBadge serverId={serverId} check={check} />
            </dd>
          </div>
        ))}
      </dl>
    </details>
  );
}

/** When the server last answered, for a table cell. */
export function ServerCheckedText({ serverId }: { serverId: string }) {
  const { live, wireguard } = useServer(serverId);
  if (live.status !== "ready") return <span className="muted">…</span>;
  if (!wireguard) return <span className="muted">never</span>;
  const at = wireguard.observedAt;
  const seconds = Math.max(0, (live.at - new Date(at).getTime()) / 1000);
  return (
    <time className="muted" dateTime={at} title={new Date(at).toISOString()}>
      {seconds < 90
        ? "just now"
        : seconds < 5400
          ? `${Math.round(seconds / 60)} min ago`
          : seconds < 172800
            ? `${Math.round(seconds / 3600)} h ago`
            : `${Math.round(seconds / 86400)} days ago`}
    </time>
  );
}
