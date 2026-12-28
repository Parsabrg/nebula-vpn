import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import {
  DnsUpstreamsControl,
  ProtocolsControl,
  ServerCdnControl,
} from "@/components/protocols-control";
import type { ServerProtocols } from "@/lib/protocols";

const setServerProtocols = vi.hoisted(() => vi.fn());
const setServerCdn = vi.hoisted(() => vi.fn());
const setServerDnsUpstreams = vi.hoisted(() => vi.fn());
vi.mock("@/lib/protocols-actions", () => ({
  setServerProtocols,
  setServerCdn,
  setServerDnsUpstreams,
}));
vi.mock("next/navigation", () => ({ useRouter: () => ({ refresh: vi.fn() }) }));
vi.mock("@/components/step-up-modal", () => ({ StepUpModal: () => null }));

const STATE: ServerProtocols = {
  server_code: "nl",
  protocols: [
    {
      name: "grpc",
      enabled: true,
      port: 8447,
      port_fixed: "the CDN route uses it",
    },
    { name: "vmess", enabled: false, port: 8454, port_fixed: null },
    { name: "hysteria", enabled: true, port: 443, port_fixed: null },
  ],
  xhttp_port: 443,
  wg_port: 51820,
  hop: "20000-50000",
  job: null,
  tls_pq: "auto",
  tls_pq_active: false,
  bbr: "on",
  bbr_active: true,
  cdn: { host: null, ready: false, problem: null },
  dns_upstreams: ["https://1.1.1.1/dns-query"],
};

describe("ServerCdnControl", () => {
  const show = (cdn: ServerProtocols["cdn"]) =>
    render(<ServerCdnControl serverId="s1" initial={{ ...STATE, cdn }} />);

  it("turns the route on", async () => {
    setServerCdn.mockResolvedValueOnce({ ok: true, data: { job: "j" } });
    const user = userEvent.setup();
    show({ host: null, ready: false, problem: null });
    await user.click(screen.getByRole("button", { name: "Turn on" }));
    await user.click(screen.getByRole("button", { name: "Set up" }));
    expect(setServerCdn).toHaveBeenCalledWith("s1", true);
  });

  it("says whether apps have it, and why it cannot be turned on", () => {
    const { unmount } = show({
      host: "cdn-nl.example.org",
      ready: false,
      problem: null,
    });
    expect(screen.getByRole("status")).toHaveTextContent(/apps do not have it/);
    unmount();
    show({ host: null, ready: false, problem: "no_dns_provider" });
    expect(screen.getByText(/save a Cloudflare token/)).toBeInTheDocument();
    expect(screen.queryByRole("button")).toBeNull();
  });
});

describe("ProtocolsControl", () => {
  beforeEach(() => setServerProtocols.mockReset());

  it("sends the protocols that are on, with their ports", async () => {
    setServerProtocols.mockResolvedValueOnce({ ok: true, data: { job: "j" } });
    const user = userEvent.setup();
    render(<ProtocolsControl serverId="s1" initial={STATE} />);
    expect(screen.getByLabelText("VLESS gRPC (TLS) port")).toBeDisabled();
    expect(
      screen.getByText(/Fixed: the CDN route uses it/),
    ).toBeInTheDocument();
    await user.click(
      screen.getByLabelText(
        "VMess raw + WebSocket (also uses the next port) on",
      ),
    );
    const hop = screen.getByLabelText("Hysteria2 port hopping");
    await user.clear(hop);
    await user.click(
      screen.getByRole("button", { name: "Apply on the server" }),
    );
    await user.click(screen.getByRole("button", { name: "Apply" }));
    expect(setServerProtocols).toHaveBeenCalledWith("s1", {
      protocols: { grpc: 8447, vmess: 8454, hysteria: 443 },
      wg_port: 51820,
      hop: "",
    });
    expect(await screen.findByText(/Sent\./)).toBeInTheDocument();
  });

  it("will not send a port that is not one", async () => {
    const user = userEvent.setup();
    render(<ProtocolsControl serverId="s1" initial={STATE} />);
    const wg = screen.getByLabelText("WireGuard port (UDP, always on)");
    await user.clear(wg);
    await user.type(wg, "70000");
    expect(
      screen.getByRole("button", { name: "Apply on the server" }),
    ).toBeDisabled();
  });

  it("shows a change being made, and why one failed", () => {
    const { rerender } = render(
      <ProtocolsControl
        serverId="s1"
        initial={{ ...STATE, job: { state: "running", reason: null } }}
      />,
    );
    expect(screen.getByRole("status")).toHaveTextContent(/making the change/);
    expect(
      screen.getByRole("button", { name: "Apply on the server" }),
    ).toBeDisabled();
    rerender(
      <ProtocolsControl
        serverId="s1"
        initial={{
          ...STATE,
          job: {
            state: "failed",
            reason: "UDP port 30000 is inside the hop range",
          },
        }}
      />,
    );
    expect(screen.getByRole("alert")).toHaveTextContent(
      "The last change was not made: UDP port 30000 is inside the hop range.",
    );
  });

  it("sends the post-quantum setting only when it was changed", async () => {
    setServerProtocols.mockResolvedValue({ ok: true, data: { job: "j" } });
    const user = userEvent.setup();
    render(<ProtocolsControl serverId="s1" initial={STATE} />);
    expect(
      screen.getByText(/Not in use on this server now/),
    ).toBeInTheDocument();
    await user.selectOptions(
      screen.getByLabelText("Post-quantum key exchange (HTTPS)"),
      "off",
    );
    await user.click(
      screen.getByRole("button", { name: "Apply on the server" }),
    );
    await user.click(screen.getByRole("button", { name: "Apply" }));
    expect(setServerProtocols).toHaveBeenCalledWith(
      "s1",
      expect.objectContaining({ tls_pq: "off" }),
    );
  });

  it("turns BBR off, and hides it on a server without the setting", async () => {
    setServerProtocols.mockResolvedValue({ ok: true, data: { job: "j" } });
    const user = userEvent.setup();
    const label = "Faster on weak connections (BBR)";
    const { unmount } = render(
      <ProtocolsControl serverId="s1" initial={STATE} />,
    );
    await user.selectOptions(screen.getByLabelText(label), "off");
    await user.click(
      screen.getByRole("button", { name: "Apply on the server" }),
    );
    await user.click(screen.getByRole("button", { name: "Apply" }));
    expect(setServerProtocols).toHaveBeenCalledWith(
      "s1",
      expect.objectContaining({ bbr: "off" }),
    );
    unmount();
    render(
      <ProtocolsControl serverId="s1" initial={{ ...STATE, bbr: null }} />,
    );
    expect(screen.queryByLabelText(label)).not.toBeInTheDocument();
  });
});

describe("DnsUpstreamsControl", () => {
  it("sends one upstream per line, by address", async () => {
    setServerDnsUpstreams.mockResolvedValueOnce({
      ok: true,
      data: { job: "j" },
    });
    const user = userEvent.setup();
    render(<DnsUpstreamsControl serverId="s1" initial={STATE} />);
    const box = screen.getByLabelText("Resolver upstreams");
    await user.type(box, "{Enter}dns.google");
    expect(
      screen.getByText(/Not an upstream by address: dns.google/),
    ).toBeInTheDocument();
    expect(
      screen.getByRole("button", { name: "Save upstreams" }),
    ).toBeDisabled();
    await user.clear(box);
    // "[[" types a "[" (user-event's own syntax uses brackets).
    await user.type(box, "tcp://1.1.1.1:53{Enter}{Enter}[[2606:4700::1111]");
    await user.click(screen.getByRole("button", { name: "Save upstreams" }));
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(setServerDnsUpstreams).toHaveBeenCalledWith("s1", [
      "tcp://1.1.1.1:53",
      "[2606:4700::1111]",
    ]);
  });

  it("says the first server's resolver is not changed here", () => {
    render(
      <DnsUpstreamsControl
        serverId="s1"
        initial={{ ...STATE, dns_upstreams: null }}
      />,
    );
    expect(screen.getByText(/control plane's/)).toBeInTheDocument();
    expect(screen.queryByLabelText("Resolver upstreams")).toBeNull();
  });
});
