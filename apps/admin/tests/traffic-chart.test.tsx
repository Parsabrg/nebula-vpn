import { render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { expect, it } from "vitest";
import { TrafficChart } from "@/components/traffic-chart";
import { lastDays, scaleTop } from "@/lib/traffic-days";

const GB = 1024 ** 3;
const data = {
  enabled: true,
  today: "2027-01-02",
  servers: [
    { id: "a", name: "Alpha" },
    { id: "b", name: "Beta" },
  ],
  items: [
    { day: "2026-12-31", serverId: "a", uploaded: 0, downloaded: 0 },
    { day: "2027-01-02", serverId: "a", uploaded: GB, downloaded: 2 * GB },
    { day: "2027-01-02", serverId: "b", uploaded: GB, downloaded: 4 * GB },
  ],
};

it("tells a day with nothing from a day nobody read", () => {
  const days = lastDays(data, 3, "");
  expect(days.map((day) => day.day)).toEqual([
    "2026-12-31",
    "2027-01-01",
    "2027-01-02",
  ]);
  expect(days[0]?.traffic).toEqual({ uploaded: 0, downloaded: 0 });
  expect(days[1]?.traffic).toBeNull();
  expect(days[2]?.traffic).toEqual({ uploaded: 2 * GB, downloaded: 6 * GB });
});

it("puts a round figure at the top of the scale, never below the data", () => {
  expect(scaleTop(0)).toBe(1024);
  expect(scaleTop(8 * GB)).toBe(10 * GB);
  expect(scaleTop(10 * GB)).toBe(10 * GB);
  expect(scaleTop(700 * GB)).toBe(1024 * GB);
});

it("shows every day as a table too, for one server or all", async () => {
  const user = userEvent.setup();
  render(<TrafficChart data={data} />);
  await user.click(screen.getByRole("button", { name: "7 days" }));
  expect(screen.getByText("8.0 GB")).toBeInTheDocument();
  await user.click(screen.getByText("Show as a table"));
  const row = (name: RegExp) => screen.getByRole("row", { name });
  expect(row(/^2 Jan \(so far\)/)).toHaveTextContent("6.0 GB2.0 GB");
  expect(row(/^1 Jan/)).toHaveTextContent("No data");
  expect(row(/^31 Dec/)).toHaveTextContent("0 B0 B");

  await user.selectOptions(screen.getByLabelText("Server"), "Beta");
  expect(row(/^2 Jan/)).toHaveTextContent("4.0 GB1.0 GB");
  expect(within(row(/^31 Dec/)).getByText("No data")).toBeInTheDocument();
});
