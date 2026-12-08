import { afterEach, expect, it, vi } from "vitest";
import { apiFetch } from "@/lib/api/client";
import { listVpnServers } from "@/lib/topology";
import { renameServer } from "@/lib/topology-actions";

vi.mock("@/lib/api/client", () => ({ apiFetch: vi.fn() }));

afterEach(() => vi.resetAllMocks());

it("sends the country only when it changes, empty to clear it", async () => {
  vi.mocked(apiFetch).mockResolvedValue({ display_name: "node-3" });

  await renameServer("s1", "node-3");
  await renameServer("s1", "node-3", "DE");
  await renameServer("s1", "node-3", "");

  const bodies = vi.mocked(apiFetch).mock.calls.map(([, init]) => init?.body);
  expect(bodies).toEqual([
    { display_name: "node-3" },
    { display_name: "node-3", country: "DE" },
    { display_name: "node-3", country: "" },
  ]);
});

it("reads a server's country, null when the API has none", async () => {
  const item = {
    id: "s1",
    code: "node-3",
    display_name: "node-3",
    state: "active",
    public_host: "n3.example.org",
    maximum_devices: 100,
  };
  vi.mocked(apiFetch).mockResolvedValue({
    items: [item, { ...item, id: "s2", country: "NL" }],
  });

  const servers = await listVpnServers();

  expect(servers.map((server) => server.country)).toEqual([null, "NL"]);
});
