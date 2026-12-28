import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { expect, it, vi } from "vitest";
import { AddUser } from "@/components/add-user";

const refresh = vi.fn();
vi.mock("next/navigation", () => ({ useRouter: () => ({ refresh }) }));
const actions = vi.hoisted(() => ({ addUser: vi.fn() }));
vi.mock("@/lib/users-actions", () => actions);

async function fill() {
  const user = userEvent.setup();
  render(<AddUser />);
  await user.click(screen.getByRole("button", { name: "Add user" }));
  await user.type(screen.getByLabelText("Email"), " new@x.test ");
  return user;
}

const submit = () =>
  screen.getAllByRole("button", { name: "Add user" }).at(-1)!;

it("emails a link and gives access to everything unless told otherwise", async () => {
  actions.addUser.mockResolvedValue({
    ok: true,
    data: { id: "u1", code: null, expiresAt: "2030-01-01T00:00:00Z" },
  });
  const user = await fill();
  await user.click(submit());

  expect(actions.addUser).toHaveBeenCalledWith({
    email: "new@x.test",
    username: null,
    withAccess: true,
    sendEmail: true,
  });
  expect(await screen.findByText(/activation email is queued/)).toBeVisible();
  expect(screen.getByRole("link", { name: "Open their page" })).toHaveAttribute(
    "href",
    "/users?user=u1",
  );
  expect(refresh).toHaveBeenCalled();
});

it("shows the code when it is to be passed on by hand", async () => {
  actions.addUser.mockResolvedValue({
    ok: true,
    data: { id: "u1", code: "abc-123", expiresAt: "2030-01-01T00:00:00Z" },
  });
  const user = await fill();
  await user.click(screen.getByLabelText(/Show me a code/));
  await user.click(submit());

  expect(await screen.findByText("abc-123")).toBeVisible();
  expect(screen.queryByText(/activation email is queued/)).toBeNull();
});

it("keeps what was typed and says why when the account exists", async () => {
  actions.addUser.mockResolvedValue({
    ok: false,
    code: "conflict",
    message: "An account with this email already exists.",
  });
  const user = await fill();
  await user.click(submit());

  expect(await screen.findByRole("alert")).toHaveTextContent("already exists");
  expect(screen.getByLabelText("Email")).toHaveValue("new@x.test");
});
