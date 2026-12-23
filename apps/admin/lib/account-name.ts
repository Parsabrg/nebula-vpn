/**
 * What the panel calls an account: its email, or "Erased account" for one
 * whose data was erased -- its address is a placeholder
 * (`deleted-<id>@deleted.invalid`) that means nothing to anyone.
 */
export function accountName(email: string): string {
  return isErased(email) ? "Erased account" : email;
}

/** Its row is kept for a while; nothing about it can be changed any more. */
export function isErased(email: string): boolean {
  return email.toLowerCase().endsWith("@deleted.invalid");
}
