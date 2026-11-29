import { expect, it } from "vitest";
import { accountName } from "@/lib/account-name";

it("names an erased account instead of showing its placeholder address", () => {
  expect(accountName("deleted-7f79641f@deleted.invalid")).toBe(
    "Erased account",
  );
  expect(accountName("ali@example.org")).toBe("ali@example.org");
});
