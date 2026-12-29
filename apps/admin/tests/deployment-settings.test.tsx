import { render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { DeploymentSettingsForm } from "@/components/deployment-settings";

const saveDeploymentSettings = vi.hoisted(() => vi.fn());
vi.mock("@/lib/settings-actions", () => ({ saveDeploymentSettings }));
vi.mock("@/components/step-up-modal", () => ({ StepUpModal: () => null }));

const initial = {
  accountRequestsEnabled: true,
  defaultDeviceLimit: 3,
  newServerDnsTunnel: true,
  dailyTraffic: false,
};

describe("DeploymentSettingsForm", () => {
  beforeEach(() => saveDeploymentSettings.mockReset());

  it("closes account requests and says what that means", async () => {
    saveDeploymentSettings.mockResolvedValueOnce({
      ok: true,
      data: { ...initial, accountRequestsEnabled: false },
    });
    const user = userEvent.setup();
    render(<DeploymentSettingsForm initial={initial} />);

    expect(screen.getByText(/^Open: anyone with the app/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Close requests" }));
    await user.click(screen.getByRole("button", { name: "Close" }));

    expect(saveDeploymentSettings).toHaveBeenCalledWith({
      ...initial,
      accountRequestsEnabled: false,
    });
    expect(
      await screen.findByText(/^Closed: the app tells people/),
    ).toBeInTheDocument();
    expect(
      screen.getByRole("button", { name: "Open requests" }),
    ).toBeInTheDocument();
  });

  it("says what turning daily traffic off deletes, and sends it only then", async () => {
    const on = { ...initial, dailyTraffic: true };
    saveDeploymentSettings.mockResolvedValueOnce({ ok: true, data: initial });
    const user = userEvent.setup();
    render(<DeploymentSettingsForm initial={on} />);

    await user.click(
      screen.getByRole("button", { name: "Turn off and delete" }),
    );
    const dialog = screen.getByRole("dialog");
    expect(dialog).toHaveTextContent("this cannot be undone");
    expect(dialog).toHaveTextContent("within 30 days");
    await user.click(
      within(dialog).getByRole("button", { name: "Turn off and delete" }),
    );
    expect(saveDeploymentSettings).toHaveBeenCalledWith(on, false);
    expect(await screen.findByText(/^Off: no daily totals/)).toBeVisible();
  });

  it("changes the device limit new accounts get", async () => {
    saveDeploymentSettings.mockResolvedValueOnce({
      ok: true,
      data: { ...initial, defaultDeviceLimit: 5 },
    });
    const user = userEvent.setup();
    render(<DeploymentSettingsForm initial={initial} />);

    await user.click(screen.getByRole("button", { name: "Change" }));
    const field = screen.getByLabelText("Devices allowed at once");
    await user.clear(field);
    await user.type(field, "5");
    await user.click(screen.getByRole("button", { name: "Save" }));

    expect(saveDeploymentSettings).toHaveBeenCalledWith({
      ...initial,
      defaultDeviceLimit: 5,
    });
    expect(await screen.findByText("5")).toBeInTheDocument();
  });

  it("refuses a device limit out of range without asking the server", async () => {
    const user = userEvent.setup();
    render(<DeploymentSettingsForm initial={initial} />);

    await user.click(screen.getByRole("button", { name: "Change" }));
    const field = screen.getByLabelText("Devices allowed at once");
    await user.clear(field);
    await user.type(field, "0");
    await user.tab();
    expect(field).toHaveAttribute("aria-invalid", "true");
    await user.click(screen.getByRole("button", { name: "Save" }));

    expect(saveDeploymentSettings).not.toHaveBeenCalled();
    expect(
      screen.getAllByText("Enter a whole number from 1 to 100.").length,
    ).toBeGreaterThan(0);
  });

  it("turns the DNS tunnel for new servers off", async () => {
    saveDeploymentSettings.mockResolvedValueOnce({
      ok: true,
      data: { ...initial, newServerDnsTunnel: false },
    });
    const user = userEvent.setup();
    render(<DeploymentSettingsForm initial={initial} />);

    expect(screen.getByText(/^On: each server you add/)).toBeInTheDocument();
    await user.click(
      screen.getByRole("button", { name: "Turn off for new servers" }),
    );
    await user.click(screen.getByRole("button", { name: "Turn off" }));

    expect(saveDeploymentSettings).toHaveBeenCalledWith({
      ...initial,
      newServerDnsTunnel: false,
    });
    expect(
      await screen.findByText(/^Off: servers you add get no DNS tunnel/),
    ).toBeInTheDocument();
  });
});
