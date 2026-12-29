import { render, screen } from "@testing-library/react";
import { expect, it, vi } from "vitest";

const getSecurityStatus = vi.hoisted(() => vi.fn(async () => [] as unknown[]));
vi.mock("@/lib/account-requests", () => ({
  listPendingAccountRequests: async () => [],
}));
vi.mock("@/lib/email-deliveries", () => ({
  listEmailDeliveries: async () => ({ items: [], total: 0 }),
}));
vi.mock("@/lib/security", () => ({ getSecurityStatus }));
vi.mock("@/lib/topology", () => ({
  getVpnServerHealth: async () => [],
  listVpnServers: async () => [],
}));
vi.mock("@/lib/users", () => ({ listUsers: async () => ({ total: 0 }) }));

const getOnlineNow = vi.hoisted(() => vi.fn());
const getDailyTraffic = vi.hoisted(() => vi.fn());
vi.mock("@/lib/traffic", () => ({ getOnlineNow, getDailyTraffic }));

import { loadAttention, OnlineTile, TrafficCard } from "@/app/(protected)/page";
import { attentionItems } from "@/lib/attention";

it("says that a check failed, not that nothing needs attention", async () => {
  expect(await loadAttention()).toEqual(attentionItems([], [], 0));
  getSecurityStatus.mockRejectedValueOnce(new Error("503"));
  const items = await loadAttention();
  render(<p>{items?.map((item) => item.text).join()}</p>);
  expect(screen.getByText("Security could not be checked")).toBeVisible();
});

it("names a server nobody could read beside the number online", async () => {
  getOnlineNow.mockResolvedValueOnce({ online: 4, unreadServers: ["Beta"] });
  render(await OnlineTile());
  expect(screen.getByRole("link")).toHaveTextContent(
    "4Online nowWithout Beta: not read lately",
  );
});

it("does not say nobody is online when it could not ask", async () => {
  getOnlineNow.mockRejectedValueOnce(new Error("503"));
  render(await OnlineTile());
  expect(screen.getByRole("link")).toHaveTextContent("?Online now");
});

it("links to the switch while daily traffic is off", async () => {
  getDailyTraffic.mockResolvedValueOnce({ enabled: false, items: [] });
  render(await TrafficCard());
  expect(screen.getByRole("link")).toHaveAttribute(
    "href",
    "/settings#daily-traffic",
  );
});
