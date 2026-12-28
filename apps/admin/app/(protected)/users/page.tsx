import { Suspense } from "react";
import type { Metadata } from "next";
import { accountName, isErased } from "@/lib/account-name";
import Link from "next/link";
import { listUsers } from "@/lib/users";
import { AddUser } from "@/components/add-user";
import { DataTable } from "@/components/data-table";
import { FilterBar, type FilterField } from "@/components/filter-bar";
import { PaginationControls } from "@/components/pagination-controls";
import { codeOptions, label } from "@/lib/labels";
import { usersHref, type UsersSearchParams } from "@/lib/users-href";
import { AccessEnds, LastUsed, Traffic } from "@/components/user-list-cells";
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
  { name: "search", label: "Name or email", type: "text", main: true },
  {
    name: "state",
    label: "State",
    type: "select",
    options: codeOptions(STATES),
  },
];

/** The quick filters: what an admin comes to this page to find. */
const VIEWS: [view: string | undefined, name: string, none: string][] = [
  [undefined, "All", "No users match these filters."],
  ["online", "Online", "Nobody is online right now."],
  ["ending", "Ending soon", "Nobody's access ends in the next 7 days."],
  ["spent", "Out of traffic", "Nobody has run out of traffic."],
  ["ended", "Ended", "Nobody's access has ended."],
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
    search: params.search,
  };
  const [view, , none] =
    VIEWS.find(([name]) => name === params.view) ?? VIEWS[0]!;

  const page = await listUsers({
    ...filterValues,
    view,
    limit: PAGE_SIZE,
    offset,
  });

  const now = new Date();
  const filters = (
    <>
      <FilterBar
        fields={FILTER_FIELDS}
        values={filterValues}
        keep={{ view, user: params.user, tab: params.tab }}
      />
      <nav className="quick-filters" aria-label="Quick filters">
        {VIEWS.map(([key, name]) => (
          <Link
            key={name}
            href={usersHref({ ...params, view: key, offset: undefined })}
            aria-current={key === view ? "page" : undefined}
          >
            {name}
          </Link>
        ))}
      </nav>
    </>
  );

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
            ? ["User", "State"]
            : ["User", "Last used", "Traffic", "Access ends", "State"]
        }
        emptyMessage={
          params.search || params.state ? "No users match these filters." : none
        }
        phone={{ side: picked ? 1 : 4 }}
        rows={page.items.map((user) => {
          const named = user.username && !isErased(user.email);
          const who = (
            <div key={user.id} className="user-cell">
              <Link
                href={usersHref({ ...params, user: user.id })}
                aria-current={user.id === picked ? "true" : undefined}
              >
                {named ? user.username : accountName(user.email)}
              </Link>
              {named ? <small>{user.email}</small> : null}
            </div>
          );
          const state = (
            <span key="state" className={`badge badge--${user.state}`}>
              {label(user.state)}
            </span>
          );
          return {
            key: user.id,
            cells: picked
              ? [who, state]
              : [
                  who,
                  <LastUsed key="used" user={user} />,
                  <Traffic key="traffic" traffic={user.traffic} />,
                  <AccessEnds
                    key="ends"
                    expiresAt={user.expiresAt}
                    now={now}
                  />,
                  state,
                ],
          };
        })}
      />

      <PaginationControls
        total={page.total}
        limit={page.limit}
        offset={page.offset}
        basePath="/users"
        searchParams={{ ...filterValues, view, user: picked, tab: params.tab }}
      />
    </section>
  );

  if (picked) {
    return (
      <div className="list-detail">
        <div className="list-detail__list">
          {filters}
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
      <section
        className="page-heading page-heading--actions"
        aria-labelledby="users-title"
      >
        <div>
          <h1 id="users-title">Users</h1>
          <p>Who has access, who is using it, and what they have left.</p>
        </div>
        <AddUser />
      </section>
      {filters}
      {table}
    </>
  );
}
