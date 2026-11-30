/**
 * What the panel calls an account: its email, or "Erased account" for one
 * whose data was erased -- its address is a placeholder
 * (`deleted-<id>@deleted.invalid`) that means nothing to anyone.
 */
export function accountName(email: string): string {
  return email.endsWith("@deleted.invalid") ? "Erased account" : email;
}
