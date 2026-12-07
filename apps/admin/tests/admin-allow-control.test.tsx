import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { AdminAllowControl } from "@/components/admin-allow-control";
import type { AdminAllow } from "@/lib/admin-allow";

const saveAdminAllow = vi.hoisted(() => vi.fn());
vi.mock("@/lib/admin-allow-actions", () => ({ saveAdminAllow }));
vi.mock("next/navigation", () => ({ useRouter: () => ({ refresh: vi.fn() }) }));
vi.mock("@/components/step-up-modal", () => ({ StepUpModal: () => null }));

const OPEN: AdminAllow = {
  allow: "any",
  your_address: "203.0.113.7",
  job: null,
};

describe("AdminAllowControl", () => {
  beforeEach(() => saveAdminAllow.mockReset());

  it("starts a list with the admin's own address", async () => {
    saveAdminAllow.mockResolvedValueOnce({ ok: true, data: { job: "j" } });
    const user = userEvent.setup();
    render(<AdminAllowControl initial={OPEN} />);
    expect(screen.getByText("203.0.113.7")).toBeInTheDocument();
    await user.click(screen.getByLabelText("Only these"));
    const box = screen.getByLabelText("Addresses and ranges");
    expect(box).toHaveValue("203.0.113.7");
    await user.type(box, ", 198.51.100.0/24");
    await user.click(screen.getByRole("button", { name: "Save" }));
    await user.click(
      screen.getAllByRole("button", { name: "Save" }).at(-1) as HTMLElement,
    );
    expect(saveAdminAllow).toHaveBeenCalledWith("203.0.113.7,198.51.100.0/24");
  });

  it("will not save an entry that is not an address", async () => {
    const user = userEvent.setup();
    render(
      <AdminAllowControl
        initial={{ ...OPEN, allow: "203.0.113.7/32", job: null }}
      />,
    );
    const box = screen.getByLabelText("Addresses and ranges");
    await user.type(box, ", panel.example.com");
    expect(
      screen.getByText(/Not an address or range: panel.example.com/),
    ).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Save" })).toBeDisabled();
  });

  it("says why the last change was not made", () => {
    render(
      <AdminAllowControl
        initial={{
          ...OPEN,
          job: { state: "failed", reason: "nginx did not take the list" },
        }}
      />,
    );
    expect(screen.getByRole("alert")).toHaveTextContent(
      "nginx did not take the list",
    );
  });
});
