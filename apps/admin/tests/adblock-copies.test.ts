import { afterEach, expect, it, vi } from "vitest";
import { apiFetch } from "@/lib/api/client";
import { listAllPermissions, listUserPermissions } from "@/lib/access";
import { listProtocolProfiles } from "@/lib/topology";

vi.mock("@/lib/api/client", () => ({ apiFetch: vi.fn() }));

afterEach(() => vi.resetAllMocks());

const profile = (code: string) => ({
  id: code,
  protocol_id: "p",
  code,
  version: 1,
  display_name: code,
  state: "active",
  transport: "ws",
  transport_security: "tls",
  requires_udp: false,
  is_full_tunnel: true,
});

const grant = (code: string) => ({
  id: code,
  user_id: "u",
  user_email: "a@example.org",
  protocol_profile_id: code,
  profile_code: code,
  profile_display_name: code,
  state: "enabled",
  granted_by_admin_id: null,
  granted_at: "2026-11-29T00:00:00Z",
  expires_at: null,
  revoked_at: null,
});

it("lists and grants no protocol's ad-block copy", async () => {
  vi.mocked(apiFetch).mockImplementation(async (path) => {
    if (path === "/v1/admin/protocol-profiles") {
      return { items: [profile("vmess-ws"), profile("vmess-ws-adblock")] };
    }
    return {
      items: [grant("vmess-ws"), grant("vmess-ws-adblock")],
      total: 2,
      limit: 200,
      offset: 0,
    };
  });

  expect((await listProtocolProfiles()).map((p) => p.code)).toEqual([
    "vmess-ws",
  ]);
  expect((await listUserPermissions("u")).map((p) => p.profileCode)).toEqual([
    "vmess-ws",
  ]);
  expect(
    (await listAllPermissions({ limit: 200, offset: 0 })).items.map(
      (p) => p.profileCode,
    ),
  ).toEqual(["vmess-ws"]);
});
