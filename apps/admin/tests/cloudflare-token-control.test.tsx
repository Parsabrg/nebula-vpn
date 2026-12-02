import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { CloudflareTokenControl } from "@/components/cloudflare-token-control";

const saveCloudflareToken = vi.hoisted(() => vi.fn());
vi.mock("@/lib/cloudflare-actions", () => ({
  saveCloudflareToken,
  resetCloudflareToken: vi.fn(),
}));
vi.mock("next/navigation", () => ({ useRouter: () => ({ refresh: vi.fn() }) }));
vi.mock("@/components/step-up-modal", () => ({ StepUpModal: () => null }));

describe("CloudflareTokenControl", () => {
  beforeEach(() => saveCloudflareToken.mockReset());

  it("tries a token, saves it and names the domains it manages", async () => {
    saveCloudflareToken.mockResolvedValueOnce({
      ok: true,
      data: { zones: ["example.org"] },
    });
    const user = userEvent.setup();
    render(
      <CloudflareTokenControl initial={{ source: null, key_ready: true }} />,
    );
    expect(screen.getByText(/made by hand/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Try and save" })).toBeDisabled();
    await user.type(
      screen.getByLabelText("Cloudflare API token"),
      "  token-0123456789abcdefghij ",
    );
    await user.click(screen.getByRole("button", { name: "Try and save" }));
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(saveCloudflareToken).toHaveBeenCalledWith(
      "  token-0123456789abcdefghij ",
    );
    expect(await screen.findByRole("status")).toHaveTextContent(
      "It can manage: example.org.",
    );
  });

  it("says which token is in use and offers the installer's back", () => {
    render(
      <CloudflareTokenControl initial={{ source: "panel", key_ready: true }} />,
    );
    expect(screen.getByText(/saved here is in use/)).toBeInTheDocument();
    expect(screen.getByLabelText("Replace the token")).toBeInTheDocument();
    expect(
      screen.getByRole("button", { name: "Use the installer's token" }),
    ).toBeInTheDocument();
  });

  it("cannot save without the settings key", () => {
    render(
      <CloudflareTokenControl
        initial={{ source: "installer", key_ready: false }}
      />,
    );
    expect(screen.getByRole("alert")).toHaveTextContent(/install.sh/);
    expect(
      screen.queryByRole("button", { name: "Use the installer's token" }),
    ).toBeNull();
  });
});
