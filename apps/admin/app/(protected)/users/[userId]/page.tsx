import { redirect } from "next/navigation";
import { usersHref } from "@/lib/users-href";

/** The address a user had before the list and the details shared a page. */
export default async function UserRedirect({
  params,
  searchParams,
}: {
  params: Promise<{ userId: string }>;
  searchParams: Promise<{ tab?: string }>;
}) {
  const { userId } = await params;
  const { tab } = await searchParams;
  redirect(usersHref({ user: userId, tab }));
}
