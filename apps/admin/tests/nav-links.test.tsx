import { render, screen } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import { NavLinks, currentHref, isCurrent } from "@/components/nav-links";

const pathname = vi.hoisted(() => ({ value: "/users/abc" }));
vi.mock("next/navigation", () => ({ usePathname: () => pathname.value }));

describe("the menu", () => {
  it("marks the section of the page you are on", () => {
    render(<NavLinks />);

    expect(screen.getByRole("link", { name: "Users" })).toHaveAttribute(
      "aria-current",
      "page",
    );
    expect(screen.getByRole("link", { name: "Overview" })).not.toHaveAttribute(
      "aria-current",
    );
  });

  it("matches whole sections, not prefixes", () => {
    expect(isCurrent("/", "/")).toBe(true);
    expect(isCurrent("/users", "/")).toBe(false);
    expect(isCurrent("/server-health/add", "/server-health")).toBe(true);
    expect(isCurrent("/users-old", "/users")).toBe(false);
  });

  it("marks only the longest matching entry", () => {
    expect(currentHref("/server-health/relays")).toBe("/server-health/relays");
    expect(currentHref("/server-health/add")).toBe("/server-health");
    expect(currentHref("/server-health")).toBe("/server-health");
    expect(currentHref("/users/abc")).toBe("/users");
    expect(currentHref("/")).toBe("/");
  });

  it("names each group for screen readers", () => {
    pathname.value = "/server-health/dns";
    render(<NavLinks />);

    const servers = screen.getByRole("list", { name: "Servers" });
    expect(servers).toContainElement(
      screen.getByRole("link", { name: "DNS records" }),
    );
    expect(
      screen
        .getAllByRole("link", { current: "page" })
        .map((l) => l.textContent),
    ).toEqual(["languageDNS records"]);
  });
});
