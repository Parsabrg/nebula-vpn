"use client";

import Link, { useLinkStatus } from "next/link";
import { usePathname } from "next/navigation";

/** The sections in five groups, each with its icon (Material Icons Outlined
 * names). Thirteen entries in one list were too many to scan; the Servers
 * pages, once reached only from a row of buttons, are entries of their own. */
const groups = [
  {
    label: null,
    items: [{ href: "/", label: "Overview", icon: "dashboard" }],
  },
  {
    label: "People",
    items: [
      { href: "/requests", label: "Requests", icon: "inbox" },
      { href: "/users", label: "Users", icon: "group" },
      { href: "/permissions", label: "Permissions", icon: "verified_user" },
      { href: "/assignments", label: "Assignments", icon: "link" },
    ],
  },
  {
    label: "Servers",
    items: [
      { href: "/server-health", label: "Servers", icon: "dns" },
      { href: "/server-health/relays", label: "Relays", icon: "hub" },
      { href: "/server-health/dns", label: "DNS records", icon: "language" },
      {
        href: "/server-health/subscription-link",
        label: "Subscription links",
        icon: "rss_feed",
      },
      { href: "/server-health/cdn", label: "CDN and web hosts", icon: "cloud" },
    ],
  },
  {
    label: "Activity",
    items: [
      { href: "/audit-log", label: "Audit log", icon: "history" },
      { href: "/email-deliveries", label: "Email", icon: "mail" },
    ],
  },
  {
    label: "Settings",
    items: [
      { href: "/settings", label: "Settings", icon: "settings" },
      { href: "/admins", label: "Admins", icon: "admin_panel_settings" },
      { href: "/security", label: "Security", icon: "shield" },
      { href: "/appearance", label: "Appearance", icon: "palette" },
      { href: "/pair-device", label: "Pair a device", icon: "qr_code_2" },
    ],
  },
] as const;

const hrefs: readonly string[] = groups.flatMap((group) =>
  group.items.map((item) => item.href),
);

/** Whether [href] is the section the viewer is in ("/users/x" is Users). */
export function isCurrent(pathname: string, href: string): boolean {
  return href === "/"
    ? pathname === "/"
    : pathname === href || pathname.startsWith(`${href}/`);
}

/** The one entry to mark: the longest that matches, so /server-health/relays
 * is Relays and not Servers as well. */
export function currentHref(pathname: string): string | undefined {
  return hrefs
    .filter((href) => isCurrent(pathname, href))
    .sort((a, b) => b.length - a.length)[0];
}

/** The menu, with the current section marked: nothing showing where you
 * were was one of the sweep's findings. Requests carries the
 * number waiting, so it shows from any page. */
export function NavLinks({
  pendingRequests = 0,
}: Readonly<{ pendingRequests?: number }>) {
  const current = currentHref(usePathname() ?? "/");
  return (
    <>
      {groups.map((group) => (
        <div className="nav-group" key={group.label ?? "home"}>
          {group.label ? (
            <p className="nav-group__label" id={`nav-${group.label}`}>
              {group.label}
            </p>
          ) : null}
          <ul
            className="nav-list"
            aria-labelledby={group.label ? `nav-${group.label}` : undefined}
          >
            {group.items.map((item) => (
              <li key={item.href}>
                <Link
                  href={item.href}
                  aria-current={item.href === current ? "page" : undefined}
                >
                  <span className="nav-icon" aria-hidden="true">
                    {item.icon}
                  </span>
                  <span className="nav-label">{item.label}</span>
                  {item.href === "/requests" && pendingRequests > 0 ? (
                    <span
                      className="nav-count"
                      aria-label={`${pendingRequests} pending`}
                    >
                      {pendingRequests}
                    </span>
                  ) : null}
                  <Pending />
                </Link>
              </li>
            ))}
          </ul>
        </div>
      ))}
    </>
  );
}

/** Shown on the link just clicked while its page loads: a slow page then
 * reads as "on its way", never as a click that did nothing. */
function Pending() {
  const { pending } = useLinkStatus();
  return pending ? <span className="nav-pending" aria-hidden="true" /> : null;
}
