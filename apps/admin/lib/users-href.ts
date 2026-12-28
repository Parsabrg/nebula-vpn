/** What the Users page reads from its address. */
export interface UsersSearchParams {
  search?: string | undefined;
  /** A quick filter: "online", "ending", "spent" or "ended". */
  view?: string | undefined;
  state?: string | undefined;
  offset?: string | undefined;
  user?: string | undefined;
  tab?: string | undefined;
}

/** The Users page's address with these filters, page and picked user. */
export function usersHref(params: UsersSearchParams): string {
  const query = new URLSearchParams();
  for (const [key, value] of Object.entries(params)) {
    if (value) {
      query.set(key, String(value));
    }
  }
  const text = query.toString();
  return text ? `/users?${text}` : "/users";
}
