import type { SecurityCheck } from "@/lib/security";
import type { VpnServerHealthItem } from "@/lib/topology";

/**
 * Overview's "Needs attention": what the Servers, Security and Email pages
 * already report as wrong, gathered in one card. Nothing new is measured.
 *
 * Behind NEBULA_ADMIN_NEEDS_ATTENTION (on unless set to "off") while it is an
 * open product decision (DESIGN_SPEC section 7, item 2).
 */
export interface AttentionItem {
  text: string;
  href: string;
  /** The page that shows and fixes it, for the card's Where column. */
  where: string;
  tone: "warning" | "danger";
  /** Items of one kind ("unreachable") are shown as one line with a count. */
  kind?: string;
  /** What the item is about (a server's code), listed under its group. */
  name?: string;
}

/** One line of the card: a single item, or several of one kind. */
export interface AttentionGroup {
  key: string;
  text: string;
  href: string;
  where: string;
  tone: "warning" | "danger";
  /** The names behind a counted line; empty for a single item. */
  names: string[];
}

export function needsAttentionEnabled(
  env: Record<string, string | undefined> = process.env,
): boolean {
  return env.NEBULA_ADMIN_NEEDS_ATTENTION !== "off";
}

export function attentionItems(
  health: readonly VpnServerHealthItem[],
  checks: readonly SecurityCheck[],
  failedEmails: number,
): AttentionItem[] {
  const items: AttentionItem[] = [];
  for (const server of health) {
    if (server.state === "degraded" || server.state === "unreachable") {
      items.push({
        text: `${server.code}: ${server.state}`,
        href: "/server-health",
        where: "Servers",
        tone: server.state === "unreachable" ? "danger" : "warning",
        kind: server.state,
        name: server.code,
      });
    }
  }
  for (const check of checks) {
    if (check.status === "warning" || check.status === "failing") {
      items.push({
        text: `${check.label}: ${check.detail}`,
        href: "/security",
        where: "Security",
        tone: check.status === "failing" ? "danger" : "warning",
      });
    }
  }
  if (failedEmails > 0) {
    items.push({
      text:
        failedEmails === 1
          ? "1 email could not be delivered"
          : `${failedEmails} emails could not be delivered`,
      href: "/email-deliveries?state=failed",
      where: "Email",
      tone: "danger",
    });
  }
  return items;
}

/**
 * Items of the same kind on the same page become one line ("56 servers
 * unreachable") holding their names; a kind with one item stays as it is.
 * Order follows the first item of each kind.
 */
export function groupAttention(
  items: readonly AttentionItem[],
): AttentionGroup[] {
  const groups = new Map<string, AttentionItem[]>();
  for (const item of items) {
    const key = item.kind
      ? `${item.where}:${item.kind}`
      : `${item.href}:${item.text}`;
    groups.set(key, [...(groups.get(key) ?? []), item]);
  }
  return [...groups].map(([key, members]) => {
    const first = members[0]!;
    if (members.length === 1) {
      return {
        key,
        text: first.text,
        href: first.href,
        where: first.where,
        tone: first.tone,
        names: [],
      };
    }
    return {
      key,
      text: `${members.length} servers ${first.kind}`,
      href: first.href,
      where: first.where,
      tone: members.some((member) => member.tone === "danger")
        ? "danger"
        : "warning",
      names: members.map((member) => member.name ?? member.text),
    };
  });
}
