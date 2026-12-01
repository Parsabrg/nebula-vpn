import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { RelayRealityToggle } from "@/components/relay-controls";

const setRelayReality = vi.hoisted(() => vi.fn());
vi.mock("@/lib/relays-actions", () => ({
  setRelayReality,
  addRelay: vi.fn(),
  removeRelay: vi.fn(),
}));
vi.mock("next/navigation", () => ({ useRouter: () => ({ refresh: vi.fn() }) }));
vi.mock("@/components/step-up-modal", () => ({ StepUpModal: () => null }));

describe("RelayRealityToggle", () => {
  beforeEach(() => setRelayReality.mockReset());

  it("warns about the relay's traffic before turning REALITY on", async () => {
    setRelayReality.mockResolvedValueOnce({ ok: true, data: null });
    const user = userEvent.setup();
    render(
      <RelayRealityToggle
        code="de-via-thr"
        displayName="Germany via Tehran"
        viaName="Tehran"
        enabled={false}
      />,
    );

    await user.click(screen.getByRole("button", { name: "Carry REALITY too" }));
    expect(setRelayReality).not.toHaveBeenCalled();
    expect(
      screen.getByText(/This can use a lot of Tehran's traffic/),
    ).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Turn on anyway" }));
    expect(setRelayReality).toHaveBeenCalledWith("de-via-thr", true);
  });

  it("turns it off again", async () => {
    setRelayReality.mockResolvedValueOnce({ ok: true, data: null });
    const user = userEvent.setup();
    render(
      <RelayRealityToggle
        code="de-via-thr"
        displayName="Germany via Tehran"
        viaName="Tehran"
        enabled
      />,
    );
    await user.click(
      screen.getByRole("button", { name: "Stop carrying REALITY" }),
    );
    await user.click(screen.getByRole("button", { name: "Stop" }));
    expect(setRelayReality).toHaveBeenCalledWith("de-via-thr", false);
  });
});
