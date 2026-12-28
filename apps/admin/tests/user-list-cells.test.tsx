import { render, screen } from "@testing-library/react";
import { expect, it } from "vitest";
import { AccessEnds, LastUsed, Traffic } from "@/components/user-list-cells";

const NOW = new Date("2026-12-28T12:00:00Z");
const GB = 1024 ** 3;

const text = (node: React.ReactNode) =>
  render(<div>{node}</div>).container.textContent;

it("says online, last used or not used yet, and never offline", () => {
  const at = "2026-12-28T09:00:00Z";
  const traffic = {
    usedBytes: 0,
    quotaBytes: null,
    remainingBytes: null,
    exhaustedAt: null,
    lifetimeBytes: 0,
    renewalDay: null,
    renewsAt: null,
  };
  expect(
    text(
      <LastUsed
        user={{ activity: "unknown", lastUsedAt: null, traffic: null }}
      />,
    ),
  ).toBe("—");
  expect(
    text(<LastUsed user={{ activity: "active", lastUsedAt: at, traffic }} />),
  ).toBe("Online now");
  expect(
    text(<LastUsed user={{ activity: "quiet", lastUsedAt: null, traffic }} />),
  ).toBe("Not used yet");
  render(<LastUsed user={{ activity: "unknown", lastUsedAt: at, traffic }} />);
  expect(screen.getByText(/May be online/)).toBeVisible();
});

it("shows what is used of an allowance, and none where there is no limit", () => {
  const traffic = (used: number, quota: number | null, exhausted = false) =>
    text(
      <Traffic
        traffic={{
          usedBytes: used * GB,
          quotaBytes: quota === null ? null : quota * GB,
          remainingBytes: null,
          exhaustedAt: exhausted ? NOW.toISOString() : null,
          lifetimeBytes: 0,
          renewalDay: null,
          renewsAt: null,
        }}
      />,
    );
  expect(traffic(41, 60)).toBe("41 of 60 GB");
  expect(traffic(0.5, 60)).toBe("512 MB of 60 GB");
  expect(traffic(12, null)).toBe("12 GB, no limit");
  expect(traffic(60, 60)).toBe("60 of 60 GB, used up");
  // Nothing allowed: no division by zero, and it is used up.
  expect(traffic(0, 0, true)).toBe("0 of 0 B, used up");
});

it("says when access ends in the words that need acting on", () => {
  const ends = (iso: string | null) =>
    text(<AccessEnds expiresAt={iso} now={NOW} />);
  expect(ends(null)).toBe("No end date");
  expect(ends("2026-12-28T20:00:00Z")).toBe("Ends within a day");
  expect(ends("2027-01-01T11:00:00Z")).toBe("Ends in 4 days");
  expect(ends("2027-03-01T12:00:00Z")).toBe("1 Mar 2027");
  expect(ends("2026-12-02T12:00:00Z")).toBe("Ended 2 Dec 2026");
});
