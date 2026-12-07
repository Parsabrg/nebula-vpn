import { render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { BackupsControl } from "@/components/backups-control";
import type { BackupSettings } from "@/lib/backups";

const saveBackups = vi.hoisted(() => vi.fn());
vi.mock("@/lib/backups-actions", () => ({
  saveBackups,
  resetBackups: vi.fn(),
}));
vi.mock("next/navigation", () => ({ useRouter: () => ({ refresh: vi.fn() }) }));
vi.mock("@/components/step-up-modal", () => ({ StepUpModal: () => null }));

const installer: BackupSettings = {
  saved: false,
  offsite: null,
  bucket: "",
  endpoint: "",
  key_id: "",
  secret_saved: false,
  key_ready: true,
  last_backup: "2026-12-02T00:05:00Z",
  last_offsite: null,
};
const saved: BackupSettings = {
  ...installer,
  saved: true,
  offsite: true,
  bucket: "nebula-backups",
  endpoint: "https://s3.eu-central-003.backblazeb2.com",
  key_id: "003abc",
  secret_saved: true,
  last_offsite: "2026-12-02T00:05:01Z",
};

describe("BackupsControl", () => {
  beforeEach(() => saveBackups.mockReset());

  it("needs every bucket detail before saving off-site copies", async () => {
    saveBackups.mockResolvedValueOnce({ ok: true, data: null });
    const user = userEvent.setup();
    render(<BackupsControl initial={installer} />);
    expect(
      screen.getByText(/choice made at install applies/),
    ).toBeInTheDocument();
    expect(screen.getByRole("alert")).toHaveTextContent(/so are they/);

    await user.click(screen.getByRole("checkbox"));
    // Save says what is missing instead of opening the confirm dialog.
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(screen.queryByRole("dialog")).toBeNull();
    expect(screen.getByLabelText("Bucket name")).toHaveAttribute(
      "aria-invalid",
      "true",
    );
    expect(screen.getByText("Enter the bucket's name.")).toHaveAttribute(
      "role",
      "alert",
    );
    await user.type(screen.getByLabelText("Bucket name"), "nebula-backups");
    await user.type(
      screen.getByLabelText("S3 endpoint"),
      "https://s3.eu-central-003.backblazeb2.com",
    );
    await user.type(screen.getByLabelText("Key ID"), "003abc");
    expect(screen.getByLabelText("Bucket name")).not.toHaveAttribute(
      "aria-invalid",
    );
    expect(screen.getByLabelText("Secret key")).toHaveAttribute(
      "aria-invalid",
      "true",
    );
    await user.type(screen.getByLabelText("Secret key"), "app-key");
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(
      screen.getByText(/also copied to nebula-backups/),
    ).toBeInTheDocument();
    await user.click(screen.getAllByRole("button", { name: "Save" }).at(-1)!);
    expect(saveBackups).toHaveBeenCalledWith({
      offsite: true,
      bucket: "nebula-backups",
      endpoint: "https://s3.eu-central-003.backblazeb2.com",
      key_id: "003abc",
      secret: "app-key",
    });
  });

  it("keeps the saved secret, and says when the last copy was missed", async () => {
    saveBackups.mockResolvedValueOnce({ ok: true, data: null });
    const user = userEvent.setup();
    const { rerender } = render(<BackupsControl initial={saved} />);
    expect(screen.queryByRole("alert")).toBeNull();
    expect(screen.getByText(/Leave empty to keep it/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Save" })).toBeEnabled();
    // A new key ID needs its own secret.
    await user.type(screen.getByLabelText("Key ID"), "9");
    // Leaving Key ID shows nothing for the field not reached yet.
    await user.tab();
    expect(screen.queryByText("Enter the key's secret.")).toBeNull();
    // Save shows it, and moves focus to it.
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(screen.getByText("Enter the key's secret.")).toBeInTheDocument();
    await waitFor(() =>
      expect(screen.getByLabelText("Secret key")).toHaveFocus(),
    );

    rerender(
      <BackupsControl
        initial={{ ...saved, last_backup: "2026-12-03T00:05:00Z" }}
      />,
    );
    expect(screen.getByText(/not copied to the bucket/)).toHaveAttribute(
      "role",
      "alert",
    );
  });

  it("does not claim backups stay here when the installer's bucket gets them", () => {
    render(
      <BackupsControl
        initial={{ ...installer, last_offsite: "2026-12-02T00:05:01Z" }}
      />,
    );
    expect(screen.queryByRole("alert")).toBeNull();
    expect(screen.getByText(/bucket chosen at install/)).toBeInTheDocument();
  });

  it("warns before keeping backups on this server only", async () => {
    saveBackups.mockResolvedValueOnce({ ok: true, data: null });
    const user = userEvent.setup();
    render(<BackupsControl initial={saved} />);
    await user.click(screen.getByRole("checkbox"));
    await user.click(screen.getByRole("button", { name: "Save" }));
    await user.click(screen.getAllByRole("button", { name: "Save" }).at(-1)!);
    expect(saveBackups).toHaveBeenCalledWith(
      expect.objectContaining({ offsite: false }),
    );
  });
});
