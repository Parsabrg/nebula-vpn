import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { StepUpModal } from "@/components/step-up-modal";

afterEach(() => {
  vi.unstubAllGlobals();
});

function Harness({ name }: { name: string }) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <button type="button" onClick={() => setOpen(true)}>
        {name}
      </button>
      <StepUpModal
        open={open}
        onCancel={() => setOpen(false)}
        onVerified={() => setOpen(false)}
      />
    </>
  );
}

describe("StepUpModal", () => {
  it("labels its own field with many on the page, empty each time", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn(async () => new Response("{}")),
    );
    const user = userEvent.setup();
    render(
      <>
        <Harness name="First" />
        <Harness name="Second" />
      </>,
    );
    for (const name of ["First", "Second", "Second"]) {
      await user.click(screen.getByRole("button", { name }));
      const code = screen.getByLabelText("Authentication code");
      expect(code.closest("dialog")).toHaveAttribute("open");
      expect(code).toHaveValue("");
      await user.type(code, "123456");
      await user.click(screen.getByRole("button", { name: "Verify" }));
    }
  });

  it("says when the panel did not answer", async () => {
    vi.stubGlobal("fetch", vi.fn().mockRejectedValue(new TypeError("offline")));
    const user = userEvent.setup();
    render(<Harness name="First" />);
    await user.click(screen.getByRole("button", { name: "First" }));
    await user.type(screen.getByLabelText("Authentication code"), "123456");
    await user.click(screen.getByRole("button", { name: "Verify" }));
    expect(await screen.findByRole("alert")).toHaveTextContent(
      "did not answer",
    );
  });
});
