import { render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";
import { SettingsNav } from "@/components/settings-nav";

const SECTIONS = [
  ["requests", "Account requests"],
  ["email", "Email"],
] as const;

function current() {
  return screen
    .getAllByRole("link")
    .filter((link) => link.getAttribute("aria-current") === "true")
    .map((link) => link.textContent);
}

describe("SettingsNav", () => {
  afterEach(() => {
    window.history.replaceState(null, "", "/settings");
  });

  it("marks the first section when the address names none", () => {
    render(<SettingsNav sections={SECTIONS} />);
    expect(current()).toEqual(["Account requests"]);
  });

  it("marks the section the address names", () => {
    window.history.replaceState(null, "", "/settings#email");
    render(<SettingsNav sections={SECTIONS} />);
    expect(current()).toEqual(["Email"]);
  });

  it("marks the first section for an unknown name", () => {
    window.history.replaceState(null, "", "/settings#nope");
    render(<SettingsNav sections={SECTIONS} />);
    expect(current()).toEqual(["Account requests"]);
  });
});
