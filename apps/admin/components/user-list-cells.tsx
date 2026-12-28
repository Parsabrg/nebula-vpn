import { LocalTime } from "@/components/local-time";
import { formatBytes } from "@/lib/format-bytes";
import type { TrafficAllowance, UserListRow } from "@/lib/users";

const DAY = 86_400_000;

/** Online now, or when any of the account's devices last moved traffic. Never
 * "offline": a server nobody could read says nothing about who is on it. */
export function LastUsed({
  user,
}: {
  user: Pick<UserListRow, "activity" | "lastUsedAt" | "traffic">;
}) {
  // Nothing could be read: that is not "not used".
  if (user.traffic === null) return "—";
  if (user.activity === "active") {
    return <span className="online">Online now</span>;
  }
  return (
    <span>
      {user.lastUsedAt ? (
        <span className="used-at">
          <LocalTime value={user.lastUsedAt} />
        </span>
      ) : (
        "Not used yet"
      )}
      {user.activity === "unknown" ? (
        <small className="user-cell__note">
          May be online: a server has not reported lately
        </small>
      ) : null}
    </span>
  );
}

export function Traffic({ traffic }: { traffic: TrafficAllowance | null }) {
  if (traffic === null) return "—";
  const used = formatBytes(traffic.usedBytes);
  if (traffic.quotaBytes === null) return `${used}, no limit`;
  const spent =
    traffic.exhaustedAt !== null || traffic.usedBytes >= traffic.quotaBytes;
  // "41 of 60 GB": the unit once where both have the same.
  const allowed = formatBytes(traffic.quotaBytes);
  const unit = allowed.slice(allowed.indexOf(" "));
  const short = used.endsWith(unit) ? used.slice(0, -unit.length) : used;
  const share = spent ? 1 : traffic.usedBytes / traffic.quotaBytes;
  return (
    <div className="traffic-cell">
      {short} of {allowed}
      {spent ? ", used up" : ""}
      <span
        className="traffic-cell__bar"
        data-level={spent ? "spent" : share >= 0.85 ? "high" : undefined}
        aria-hidden="true"
      >
        <span style={{ width: `${Math.round(share * 100)}%` }} />
      </span>
    </div>
  );
}

export function AccessEnds({
  expiresAt,
  now,
}: {
  expiresAt: string | null;
  now: Date;
}) {
  if (expiresAt === null) return "No end date";
  const left = new Date(expiresAt).getTime() - now.getTime();
  const date = <LocalTime value={expiresAt} dateOnly />;
  if (left <= 0) return <span className="ends ends--past">Ended {date}</span>;
  if (left > 7 * DAY) return <span className="ends--on">{date}</span>;
  const days = Math.ceil(left / DAY);
  return (
    <span className="ends ends--soon">
      {left < DAY ? "Ends within a day" : `Ends in ${days} days`}
    </span>
  );
}
