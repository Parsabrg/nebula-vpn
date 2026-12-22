import { readCsrfCookie } from "./csrf-client";

/**
 * Signs out and opens the sign-in page with a full load, so no page is left
 * showing buttons that can only fail. The logout route clears the cookies
 * even when the API refuses the request (a spent CSRF token).
 */
export async function endSession(reason?: "expired"): Promise<void> {
  const csrfToken = readCsrfCookie();
  try {
    await fetch("/api/admin/auth/logout", {
      method: "POST",
      headers: csrfToken ? { "X-CSRF-Token": csrfToken } : {},
      body: "{}",
    });
  } finally {
    const here = window.location.pathname + window.location.search;
    window.location.assign(
      reason
        ? `/login?reason=${reason}&next=${encodeURIComponent(here)}`
        : "/login",
    );
  }
}

/** [value] if it is a page of this panel to return to, else "/". */
export function safeReturnPath(value: string | null): string {
  if (!value?.startsWith("/")) return "/";
  // Read as the browser reads it: it drops a tab or a line break, so
  // "/<tab>/evil.example" is another site.
  const base = "https://panel.invalid";
  const url = URL.canParse(value, base) ? new URL(value, base) : null;
  if (
    url?.origin !== base ||
    url.pathname === "/login" ||
    url.pathname.startsWith("/api/")
  ) {
    return "/";
  }
  return url.pathname + url.search;
}

/** True, after starting the sign-out, when an action found the session gone. */
export function endedSession(result: { ok: boolean; code?: string }): boolean {
  if (result.ok || result.code !== "signed_out") {
    return false;
  }
  void endSession("expired");
  return true;
}
