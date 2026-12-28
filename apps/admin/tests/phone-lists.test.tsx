import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { expect, it, vi } from "vitest";
import { DataTable } from "@/components/data-table";
import { FilterBar } from "@/components/filter-bar";
import { PermissionsPanel } from "@/components/permissions-panel";
import { SettingsNav } from "@/components/settings-nav";

vi.mock("@/lib/access-actions", () => ({}));
vi.mock("next/navigation", () => ({ useRouter: () => ({}) }));

it("gives each cell its place in a phone's short row", () => {
  render(
    <DataTable
      caption="Users"
      headers={["Email", "Name", "State", "Limit", "Note"]}
      emptyMessage=""
      phone={{ side: 2, hide: [3] }}
      rows={[{ key: "a", cells: ["a@example.test", "a", "Active", "3", "—"] }]}
    />,
  );
  expect(screen.getAllByRole("cell").map((cell) => cell.dataset.phone)).toEqual(
    ["title", "rest", "side", "hide", "hide"],
  );
});

it("counts the filters in use on the button that unfolds them", async () => {
  render(
    <FilterBar
      fields={[{ name: "email", label: "Email", type: "text" }]}
      values={{ email: "a" }}
    />,
  );
  const button = screen.getByRole("button", { name: "Filters (1 on)" });
  await userEvent.click(button);
  expect(button).toHaveAttribute("aria-expanded", "true");
  expect(screen.getByRole("link", { name: "Clear" })).toBeVisible();
});

it("opens the settings section picked from the list", async () => {
  render(
    <SettingsNav
      sections={[
        ["requests", "Account requests"],
        ["email", "Email"],
      ]}
    />,
  );
  await userEvent.selectOptions(screen.getByLabelText("Section"), "Email");
  expect(window.location.hash).toBe("#email");
});

it("leaves granting everything to the notice while nothing is granted", () => {
  const profile = { id: "p", displayName: "VLESS" };
  render(
    <PermissionsPanel
      userId="u"
      initialPermissions={[]}
      profiles={[profile] as never}
    />,
  );
  expect(screen.queryByRole("button", { name: /Grant all/ })).toBeNull();
  expect(
    screen.getByRole("button", { name: "Grant permission" }),
  ).toBeVisible();
});
