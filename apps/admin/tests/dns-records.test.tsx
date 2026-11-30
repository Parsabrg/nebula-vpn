import { render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { DnsRecordsView } from "@/components/dns-records";

const checkDnsRecords = vi.hoisted(() => vi.fn());
const applyDnsRecords = vi.hoisted(() => vi.fn());
vi.mock("@/lib/topology-actions", () => ({ checkDnsRecords, applyDnsRecords }));
vi.mock("@/components/step-up-modal", () => ({ StepUpModal: () => null }));

const panel = {
  name: "panel.example.org",
  type: "A",
  value: "198.51.100.7",
  purpose: "control-plane",
  proxied: false,
  ok: true,
  found: ["198.51.100.7"],
  detail: "panel.example.org → 198.51.100.7",
};
const cdn = {
  name: "cdn.example.org",
  type: "A",
  value: "198.51.100.7",
  purpose: "cdn",
  proxied: true,
  ok: false,
  found: ["198.51.100.7"],
  detail: "points straight at the server: turn the CDN proxy on",
};

describe("DnsRecordsView", () => {
  beforeEach(() => {
    checkDnsRecords.mockReset();
    applyDnsRecords.mockReset();
  });

  it("puts what needs fixing first, then says all is in place once fixed", async () => {
    checkDnsRecords
      .mockResolvedValueOnce({
        ok: true,
        data: { provider: null, items: [panel, cdn] },
      })
      .mockResolvedValueOnce({
        ok: true,
        data: {
          provider: null,
          items: [panel, { ...cdn, ok: true, detail: "goes through the CDN" }],
        },
      });
    render(<DnsRecordsView />);

    expect(
      await screen.findByText("1 of 2 need fixing at your DNS provider."),
    ).toBeInTheDocument();
    const first = screen.getAllByRole("row")[1]!;
    expect(within(first).getByText("cdn.example.org")).toBeInTheDocument();
    expect(within(first).getByText("✗ Fix")).toBeInTheDocument();
    expect(within(first).getByText("Proxied")).toBeInTheDocument();
    expect(within(first).getByText("CDN route")).toBeInTheDocument();
    expect(
      screen.getByRole("button", { name: "Copy records to fix" }),
    ).toBeInTheDocument();

    await userEvent.click(screen.getByRole("button", { name: "Check again" }));
    expect(
      await screen.findByText("Every record is in place."),
    ).toBeInTheDocument();
    expect(
      screen.queryByRole("button", { name: "Copy records to fix" }),
    ).not.toBeInTheDocument();
  });

  it("offers no Cloudflare button without a token", async () => {
    checkDnsRecords.mockResolvedValueOnce({
      ok: true,
      data: { provider: null, items: [cdn] },
    });
    render(<DnsRecordsView />);
    await screen.findByText("1 of 1 need fixing at your DNS provider.");
    expect(
      screen.queryByRole("button", { name: "Fix them at Cloudflare" }),
    ).not.toBeInTheDocument();
  });

  it("fixes the records at Cloudflare and says what changed", async () => {
    const missing = {
      ...panel,
      ok: false,
      found: [],
      detail: "panel.example.org has no A record yet",
    };
    checkDnsRecords.mockResolvedValueOnce({
      ok: true,
      data: { provider: "cloudflare", items: [missing] },
    });
    applyDnsRecords.mockResolvedValueOnce({
      ok: true,
      data: {
        provider: "cloudflare",
        items: [panel],
        applied: [
          {
            name: panel.name,
            type: "A",
            change: "created",
            detail: "created",
            ok: true,
          },
        ],
      },
    });
    const user = userEvent.setup();
    render(<DnsRecordsView />);

    await user.click(
      await screen.findByRole("button", { name: "Fix them at Cloudflare" }),
    );
    await user.click(screen.getByRole("button", { name: "Fix them" }));

    expect(
      await screen.findByText("Every record is in place."),
    ).toBeInTheDocument();
    expect(
      screen.getByText(/A panel\.example\.org: created at Cloudflare/),
    ).toBeInTheDocument();
    expect(applyDnsRecords).toHaveBeenCalledOnce();
  });

  it("shows an error it could not check", async () => {
    checkDnsRecords.mockResolvedValueOnce({
      ok: false,
      message: "The API did not answer.",
    });
    render(<DnsRecordsView />);
    expect(await screen.findByRole("alert")).toHaveTextContent(
      "The API did not answer.",
    );
  });

  it("sets the CDN route up again when every record is in place", async () => {
    checkDnsRecords.mockResolvedValueOnce({
      ok: true,
      data: { provider: "cloudflare", items: [panel] },
    });
    applyDnsRecords.mockResolvedValueOnce({
      ok: true,
      data: {
        provider: "cloudflare",
        items: [panel],
        applied: [
          {
            name: "cdn.example.org",
            type: "origin rules",
            change: "created",
            detail: "cdn.example.org to the server's port",
            ok: true,
          },
          {
            name: "cdn.example.org",
            type: "websockets",
            change: null,
            detail: "websockets already on",
            ok: true,
          },
          {
            name: "cdn.example.org",
            type: "cdn",
            change: null,
            detail: "Cloudflare refused it",
            ok: false,
          },
        ],
      },
    });
    const user = userEvent.setup();
    render(<DnsRecordsView />);

    await user.click(
      await screen.findByRole("button", { name: "Set up again at Cloudflare" }),
    );
    await user.click(screen.getByRole("button", { name: "Set up again" }));

    expect(
      await screen.findByText(
        /✓ origin rules cdn\.example\.org: created at Cloudflare: cdn\.example\.org to the server's port/,
      ),
    ).toBeInTheDocument();
    expect(
      screen.getByText(/· websockets cdn\.example\.org: websockets already on/),
    ).toBeInTheDocument();
    expect(
      screen.getByText(/✗ cdn cdn\.example\.org: Cloudflare refused it/),
    ).toBeInTheDocument();
  });
});
