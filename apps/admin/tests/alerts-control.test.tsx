import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { AlertsControl } from "@/components/alerts-control";

const saveAlerts = vi.hoisted(() => vi.fn());
vi.mock("@/lib/alerts-actions", () => ({ saveAlerts }));
vi.mock("next/navigation", () => ({ useRouter: () => ({ refresh: vi.fn() }) }));
vi.mock("@/components/step-up-modal", () => ({ StepUpModal: () => null }));

describe("AlertsControl", () => {
  beforeEach(() => saveAlerts.mockReset());

  it("starts from the install's settings and saves an address and limit", async () => {
    saveAlerts.mockResolvedValueOnce({ ok: true, data: null });
    const user = userEvent.setup();
    render(
      <AlertsControl
        initial={{ alert_email: null, traffic_gb_per_day: null }}
      />,
    );
    expect(
      screen.getByText(/settings chosen at install apply/),
    ).toBeInTheDocument();
    expect(screen.getByLabelText(/Traffic alert/)).toHaveValue("300");
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(screen.getByLabelText("Send alerts to")).toHaveAttribute(
      "aria-invalid",
      "true",
    );
    expect(screen.getByRole("alert")).toHaveTextContent(/one email address/);

    await user.type(screen.getByLabelText("Send alerts to"), "ops@example.org");
    await user.clear(screen.getByLabelText(/Traffic alert/));
    await user.type(screen.getByLabelText(/Traffic alert/), "150");
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(screen.getByText(/above 150 GB a day/)).toBeInTheDocument();
    await user.click(screen.getAllByRole("button", { name: "Save" }).at(-1)!);
    expect(saveAlerts).toHaveBeenCalledWith({
      alert_email: "ops@example.org",
      traffic_gb_per_day: 150,
    });
  });

  it("warns before turning email and the traffic alert off", async () => {
    saveAlerts.mockResolvedValueOnce({ ok: true, data: null });
    const user = userEvent.setup();
    render(
      <AlertsControl
        initial={{ alert_email: "ops@example.org", traffic_gb_per_day: 300 }}
      />,
    );
    await user.click(screen.getByRole("checkbox"));
    expect(screen.getByRole("alert")).toHaveTextContent(/nobody is told/);
    await user.clear(screen.getByLabelText(/Traffic alert/));
    await user.type(screen.getByLabelText(/Traffic alert/), "0");
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(screen.getByText(/won't hear about a server/)).toBeInTheDocument();
    await user.click(screen.getAllByRole("button", { name: "Save" }).at(-1)!);
    expect(saveAlerts).toHaveBeenCalledWith({
      alert_email: "off",
      traffic_gb_per_day: 0,
    });
  });
});
