import { Suspense } from "react";
import type { Metadata } from "next";
import { accountName } from "@/lib/account-name";
import Link from "next/link";
import { listUsers } from "@/lib/users";
import { DataTable } from "@/components/data-table";
import { FilterBar, type FilterField } from "@/components/filter-bar";
import { PaginationControls } from "@/components/pagination-controls";
import { LocalTime } from "@/components/local-time";
import { codeOptions, label } from "@/lib/labels";
import { usersHref, type UsersSearchParams } from "@/lib/users-href";
import { UserDetail } from "./user-detail";

export async function generateMetadata({
  searchParams,
}: {
  searchParams: Promise<UsersSearchParams>;
}): Promise<Metadata> {
  return { title: (await searchParams).user ? "User detail" : "Users" };
}

const PAGE_SIZE = 25;

const STATES = ["pending_activation", "active", "suspended", "disabled"];

const FILTER_FIELDS: FilterField[] = [
  {
    name: "state",
    label: "State",
    type: "select",
    options: codeOptions(STATES),
  },
  { name: "email_prefix", label: "Email starts with", type: "text" },
  { name: "username_prefix", label: "Username starts with", type: "text" },
];

export default async function UsersPage({
  searchParams,
}: {
  searchParams: Promise<UsersSearchParams>;
}) {
  const params = await searchParams;
  const offset = Number(params.offset ?? 0) || 0;
  const filterValues = {
    state: params.state,
    email_prefix: params.email_prefix,
    username_prefix: params.username_prefix,
  };

  const page = await listUsers({
    ...(params.state ? { state: params.state } : {}),
    ...(params.email_prefix ? { emailPrefix: params.email_prefix } : {}),
    ...(params.username_prefix
      ? { usernamePrefix: params.username_prefix }
      : {}),
    limit: PAGE_SIZE,
    offset,
  });

  // Beside a picked user the list only has to tell people apart.
  const picked = params.user;
  const table = (
    <section className="status-card" aria-labelledby="users-list-title">
      <h2 id="users-list-title">
        Users
        <span className="count-badge">{page.total}</span>
      </h2>
      <DataTable
        wide
        caption="Users"
        headers={
          picked
            ? ["Email", "State"]
            : ["Email", "Username", "State", "Device limit", "Created"]
        }
        emptyMessage="No users match these filters."
        numeric={picked ? [] : [3]}
        phone={{ side: picked ? 1 : 2, hide: [3, 4] }}
        rows={page.items.map((user) => {
          const email = (
            <Link
              key={user.id}
              href={usersHref({ ...params, user: user.id })}
              aria-current={user.id === picked ? "true" : undefined}
            >
              {accountName(user.email)}
            </Link>
          );
          const state = (
            <span key="state" className={`badge badge--${user.state}`}>
              {label(user.state)}
            </span>
          );
          return {
            key: user.id,
            cells: picked
              ? [email, state]
              : [
                  email,
                  user.username ?? "—",
                  state,
                  <span key="limit" className="numeric">
                    {user.deviceLimit}
                  </span>,
                  <span key="created" className="muted">
                    <LocalTime value={user.createdAt} dateOnly />
                  </span>,
                ],
          };
        })}
      />

      <PaginationControls
        total={page.total}
        limit={page.limit}
        offset={page.offset}
        basePath="/users"
        searchParams={{ ...filterValues, user: picked, tab: params.tab }}
      />
    </section>
  );

  if (picked) {
    return (
      <div className="list-detail">
        <div className="list-detail__list">
          <FilterBar fields={FILTER_FIELDS} values={filterValues} />
          {table}
        </div>
        <div className="list-detail__detail">
          {/* Keyed by user: the forms inside keep what they were given first,
              and must never show one user's values under another's name. */}
          <Suspense key={picked} fallback={<p role="status">Loading user…</p>}>
            <UserDetail userId={picked} params={params} />
          </Suspense>
        </div>
      </div>
    );
  }

  return (
    <>
      <section className="page-heading" aria-labelledby="users-title">
        <h1 id="users-title">Users</h1>
        <p>Search and review user accounts.</p>
      </section>
      <FilterBar fields={FILTER_FIELDS} values={filterValues} />
      {table}
    </>
  );
}
