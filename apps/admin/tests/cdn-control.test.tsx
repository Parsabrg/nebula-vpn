import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { CdnControl, parseNames } from "@/components/cdn-control";

const saveCdnSettings = vi.hoisted(() => vi.fn());
vi.mock("@/lib/cdn-actions", () => ({ saveCdnSettings }));
vi.mock("next/navigation", () => ({ useRouter: () => ({ refresh: vi.fn() }) }));
vi.mock("@/components/step-up-modal", () => ({ StepUpModal: () => null }));

const initial = {
  cdn_hosts: ["cdn.example.org"],
  other_cdn_hosts: [],
  cdn_ech: "cloudflare-ech.com+udp://1.1.1.1",
  cdn_servers: [],
  route_order: "direct" as const,
};

describe("CdnControl", () => {
  beforeEach(() => saveCdnSettings.mockReset());

  it("splits names on lines, commas and spaces", () => {
    expect(
      parseNames(" A.example.org\n\nb.example.net, c.example.com "),
    ).toEqual(["a.example.org", "b.example.net", "c.example.com"]);
  });

  it("saves another CDN beside the Cloudflare name, and the order", async () => {
    saveCdnSettings.mockResolvedValueOnce({ ok: true, data: null });
    const user = userEvent.setup();
    render(
      <CdnControl
        initial={initial}
        sources={{ cdn_hosts: "environment" }}
        serverCodes={["de"]}
      />,
    );

    expect(screen.getByRole("button", { name: "Save" })).toBeDisabled();
    await user.type(
      screen.getByLabelText("Other CDN names"),
      "other.example.app",
    );
    expect(screen.getByLabelText("The server's own address")).toBeChecked();
    await user.click(screen.getByLabelText("The CDN"));
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(screen.getByText(/Apps get 2 routes/)).toBeInTheDocument();
    await user.click(screen.getAllByRole("button", { name: "Save" }).at(-1)!);

    expect(saveCdnSettings).toHaveBeenCalledWith({
      ...initial,
      other_cdn_hosts: ["other.example.app"],
      route_order: "cdn",
    });
  });

  it("asks which servers only when there is more than one", () => {
    const { rerender } = render(
      <CdnControl initial={initial} sources={{}} serverCodes={["de"]} />,
    );
    expect(screen.queryByText("Servers behind these names")).toBeNull();
    rerender(
      <CdnControl initial={initial} sources={{}} serverCodes={["de", "nl"]} />,
    );
    expect(screen.getByText("Servers behind these names")).toBeInTheDocument();
  });
});
