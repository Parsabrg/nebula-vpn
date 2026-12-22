/**
 * The DNS tunnel's engines, in the order the panel and the app show them.
 *
 * Not in lib/topology-actions.ts: a "use server" file exports only async
 * functions, and a client component that imported this list from there got a
 * server reference instead of the array, so the Servers page failed to render.
 */
export const DNS_TUNNEL_ENGINES = ["cottendns", "stormdns", "soar"] as const;
export type DnsTunnelEngine = (typeof DNS_TUNNEL_ENGINES)[number];
