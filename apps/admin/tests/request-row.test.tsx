import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { RequestRow } from "@/components/request-row";

const actions = vi.hoisted(() => ({
  approveAccountRequest: vi.fn(),
  rejectAccountRequest: vi.fn(),
}));
vi.mock("@/lib/account-requests-actions", () => actions);

const REQUEST = {
  id: "r1",
  email: "a@x.test",
  username: null,
  state: "pending" as const,
  createdAt: "2030-01-01T00:00:00Z",
  taken: [],
};

describe("RequestRow", () => {
  it.each([true, false])("approves with access: %s", async (withAccess) => {
    actions.approveAccountRequest.mockResolvedValue({
      ok: true,
      data: REQUEST,
    });
    const user = userEvent.setup();
    render(
      <table>
        <tbody>
          <RequestRow request={REQUEST} />
        </tbody>
      </table>,
    );
    await user.click(screen.getByRole("button", { name: "Approve" }));
    const box = screen.getByRole("checkbox", {
      name: "Give access to all servers and protocols",
    });
    expect(box).toBeChecked();
    if (!withAccess) {
      await user.click(box);
      expect(screen.getByText(/They cannot connect until/)).toBeInTheDocument();
    }
    await user.click(
      screen.getAllByRole("button", { name: "Approve" }).at(-1)!,
    );
    expect(actions.approveAccountRequest).toHaveBeenLastCalledWith(
      "r1",
      withAccess,
    );
    expect(await screen.findByText(/email is queued/)).toBeInTheDocument();
  });
});
