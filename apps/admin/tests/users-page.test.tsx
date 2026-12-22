import { describe, expect, it } from "vitest";
import { usersHref } from "@/lib/users-href";

describe("usersHref", () => {
  it("keeps the filters and page when a user is picked", () => {
    expect(
      usersHref({ state: "active", offset: "25", user: "u1", tab: undefined }),
    ).toBe("/users?state=active&offset=25&user=u1");
  });

  it("is the plain list when nothing is set", () => {
    expect(usersHref({ state: "", user: undefined })).toBe("/users");
  });

  it("escapes what came from the address", () => {
    expect(usersHref({ email_prefix: "a&user=x" })).toBe(
      "/users?email_prefix=a%26user%3Dx",
    );
  });
});
