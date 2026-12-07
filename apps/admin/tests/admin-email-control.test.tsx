import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { AdminEmailControl } from "@/components/admin-email-control";

const saveAdminEmail = vi.hoisted(() => vi.fn());
vi.mock("@/lib/admin-email-actions", () => ({ saveAdminEmail }));
vi.mock("next/navigation", () => ({ useRouter: () => ({ refresh: vi.fn() }) }));
vi.mock("@/components/step-up-modal", () => ({ StepUpModal: () => null }));

describe("AdminEmailControl", () => {
  beforeEach(() => saveAdminEmail.mockReset());

  it("saves a new address and names each server's outcome", async () => {
    saveAdminEmail.mockResolvedValueOnce({
      ok: true,
      data: {
        servers: [
          { server_code: "de", outcome: "sent" },
          { server_code: "nl", outcome: "unreachable" },
        ],
      },
    });
    const user = userEvent.setup();
    render(<AdminEmailControl initial={{ email: "old@example.org" }} />);
    const save = () => screen.getAllByRole("button", { name: "Save" });
    expect(save()[0]).toBeDisabled(); // unchanged
    const box = screen.getByLabelText("Admin email");
    await user.clear(box);
    await user.type(box, "ops@example");
    expect(screen.getByText(/Enter one email address/)).toBeInTheDocument();
    await user.type(box, ".org");
    await user.click(save()[0] as HTMLElement);
    await user.click(save().at(-1) as HTMLElement);
    expect(saveAdminEmail).toHaveBeenCalledWith("ops@example.org");
    expect(await screen.findByText("de: sent")).toBeInTheDocument();
    expect(screen.getByText(/nl: did not answer/)).toBeInTheDocument();
  });
});
