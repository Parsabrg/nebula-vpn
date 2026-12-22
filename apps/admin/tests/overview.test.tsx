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

import { loadAttention } from "@/app/(protected)/page";
import { attentionItems } from "@/lib/attention";

it("says that a check failed, not that nothing needs attention", async () => {
  expect(await loadAttention()).toEqual(attentionItems([], [], 0));
  getSecurityStatus.mockRejectedValueOnce(new Error("503"));
  const items = await loadAttention();
  render(<p>{items?.map((item) => item.text).join()}</p>);
  expect(screen.getByText("Security could not be checked")).toBeVisible();
});
