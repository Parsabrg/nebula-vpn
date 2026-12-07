import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { MailControl, testOutcome } from "@/components/mail-control";
import type { MailSettings } from "@/lib/mail";

const saveMail = vi.hoisted(() => vi.fn());
const sendTestMail = vi.hoisted(() => vi.fn());
vi.mock("@/lib/mail-actions", () => ({
  saveMail,
  sendTestMail,
  resetMail: vi.fn(),
}));
vi.mock("next/navigation", () => ({ useRouter: () => ({ refresh: vi.fn() }) }));
vi.mock("@/components/step-up-modal", () => ({ StepUpModal: () => null }));

const installer: MailSettings = {
  saved: false,
  provider: null,
  email_from: null,
  smtp_host: "",
  smtp_port: 587,
  smtp_username: "",
  smtp_security: "starttls",
  secret_saved: false,
  key_ready: true,
  last_test: null,
};

describe("MailControl", () => {
  beforeEach(() => {
    saveMail.mockReset();
    sendTestMail.mockReset();
  });

  it("needs the password before saving SMTP with a username", async () => {
    saveMail.mockResolvedValueOnce({ ok: true, data: null });
    const user = userEvent.setup();
    render(<MailControl initial={installer} />);
    expect(
      screen.getByText(/chosen when the server was installed/),
    ).toBeInTheDocument();

    await user.type(screen.getByLabelText("Send emails from"), "a@example.org");
    await user.type(screen.getByLabelText("SMTP host"), "smtp.example.org");
    await user.type(screen.getByLabelText("Username"), "a@example.org");
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(screen.queryByRole("dialog")).toBeNull();
    expect(screen.getByLabelText("Password")).toHaveAttribute(
      "aria-invalid",
      "true",
    );
    expect(screen.getByLabelText("Password")).toHaveAccessibleDescription(
      /app password.*Enter the password\./,
    );
    await user.type(screen.getByLabelText("Password"), "app-pass");
    await user.click(screen.getByRole("button", { name: "Save" }));
    await user.click(screen.getAllByRole("button", { name: "Save" }).at(-1)!);

    expect(saveMail).toHaveBeenCalledWith({
      provider: "smtp",
      email_from: "a@example.org",
      smtp_host: "smtp.example.org",
      smtp_port: 587,
      smtp_username: "a@example.org",
      smtp_security: "starttls",
      secret: "app-pass",
    });
  });

  it("keeps a saved key unless a new one is typed, and TLS changes the port", async () => {
    const user = userEvent.setup();
    render(
      <MailControl
        initial={{
          ...installer,
          saved: true,
          provider: "resend",
          email_from: "a@example.org",
          secret_saved: true,
        }}
      />,
    );
    expect(screen.getByText(/Saved \(encrypted\)/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Save" })).toBeEnabled();
    await user.selectOptions(screen.getByLabelText("Send with"), "smtp");
    await user.selectOptions(screen.getByLabelText("Encryption"), "tls");
    expect(screen.getByLabelText("Port")).toHaveValue("465");
  });

  it("warns when the server cannot encrypt a password", () => {
    render(
      <MailControl
        initial={{ ...installer, provider: "resend", key_ready: false }}
      />,
    );
    expect(screen.getByRole("alert")).toHaveTextContent(/install\.sh/);
  });

  it("sends a test and explains the last one", async () => {
    sendTestMail.mockResolvedValueOnce({
      ok: true,
      data: { to: "me@example.org" },
    });
    const user = userEvent.setup();
    render(<MailControl initial={installer} />);
    await user.click(screen.getByRole("button", { name: "Send test email" }));
    expect(sendTestMail).toHaveBeenCalledWith("");
    expect(
      await screen.findByText("Queued for me@example.org."),
    ).toBeInTheDocument();
    const at = "2026-12-02T00:00:00Z";
    expect(
      testOutcome({ state: "sent", result_code: null, to: "x@y.org", at }),
    ).toMatch(/spam/);
    expect(
      testOutcome({
        state: "pending",
        result_code: "send_failed",
        to: "x@y.org",
        at,
      }),
    ).toMatch(/refused/);
  });
});
