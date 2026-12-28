import { render, screen } from "@testing-library/react";
import { expect, it, vi } from "vitest";
import { TabStrip } from "@/components/tab-strip";

it("scrolls the strip until the current tab is in the middle", () => {
  vi.spyOn(Element.prototype, "getBoundingClientRect").mockImplementation(
    function (this: Element) {
      return this.tagName === "NAV"
        ? new DOMRect(0, 0, 300, 40)
        : new DOMRect(400, 0, 100, 40);
    },
  );
  render(
    <TabStrip label="Sections" current="traffic">
      <a href="#traffic" aria-current="page">
        Traffic
      </a>
    </TabStrip>,
  );
  // The tab's middle (450) less the strip's own middle (150).
  expect(screen.getByRole("navigation").scrollLeft).toBe(300);
  vi.restoreAllMocks();
});
