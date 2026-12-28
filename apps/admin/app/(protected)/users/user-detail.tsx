import { accountName, isErased } from "@/lib/account-name";
import Link from "next/link";
import { label } from "@/lib/labels";
import { getUserDetail } from "@/lib/users";
import { listUserAssignments, listUserPermissions } from "@/lib/access";
import { listProtocolProfiles, listVpnServers } from "@/lib/topology";
import { UserAccountActions } from "@/components/user-account-actions";
import { UserIdentityControl } from "@/components/user-identity-control";
import { UserStatusControl } from "@/components/user-status-control";
import { DeviceRow } from "@/components/device-row";
import { SessionRow } from "@/components/session-row";
import { TabStrip } from "@/components/tab-strip";
import { PermissionsPanel } from "@/components/permissions-panel";
import { AssignmentsPanel } from "@/components/assignments-panel";
import { AccessReadiness } from "@/components/access-readiness";
import { DeviceLimitControl } from "@/components/device-limit-control";
import { DnsProfileControl } from "@/components/dns-profile-control";
import { ExpiryControl } from "@/components/expiry-control";
import { TrafficAllowancePanel } from "@/components/traffic-allowance-panel";
import { LocalTime } from "@/components/local-time";
import { usersHref, type UsersSearchParams } from "@/lib/users-href";

/** The design's tabs, each its own address so it can be linked to and the
 * back button returns to it. */
const TABS = [
  ["account", "Account"],
  ["devices", "Devices"],
  ["sessions", "Sessions"],
  ["access", "Protocols & servers"],
  ["traffic", "Traffic"],
] as const;
type Tab = (typeof TABS)[number][0];

/** One user, beside the list on a big screen and in its place on others. */
export async function UserDetail({
  userId,
  params,
}: {
  userId: string;
  params: UsersSearchParams;
}) {
  const tab: Tab = TABS.some(([key]) => key === params.tab)
    ? (params.tab as Tab)
    : "account";
  const back = (
    <Link
      className="crumb"
      href={usersHref({ ...params, user: undefined, tab: undefined })}
    >
      <span className="icon" aria-hidden="true">
        arrow_back
      </span>
      Users
    </Link>
  );
  const detail = await getUserDetail(userId);
  if (!detail) {
    return (
      <>
        {back}
        <section className="page-heading" aria-labelledby="user-detail-title">
          <h1 id="user-detail-title">Account not available</h1>
          <p>It may have been deleted. If not, reload the page to try again.</p>
        </section>
      </>
    );
  }
  const { user, devices, sessions, traffic } = detail;
  const [permissions, assignments, allProfiles, servers] = await Promise.all([
    listUserPermissions(user.id),
    listUserAssignments(user.id),
    listProtocolProfiles(),
    listVpnServers(),
  ]);

  // As on the Permissions page: a withdrawn protocol is not granted any more.
  const profiles = allProfiles.filter((p) => p.state !== "deprecated");

  const grantedProfileIds = new Set(
    permissions
      .filter((p) => p.state === "enabled")
      .map((p) => p.protocolProfileId),
  );
  const assignedServerIds = new Set(
    assignments.filter((a) => a.state === "active").map((a) => a.vpnServerId),
  );

  const counts: Partial<Record<Tab, number>> = {
    devices: devices.length,
    sessions: sessions.length,
  };

  return (
    <>
      {back}
      <section className="page-heading" aria-labelledby="user-detail-title">
        <h1 id="user-detail-title">
          {accountName(user.email)}
          <span className={`badge badge--${user.state}`}>
            {label(user.state)}
          </span>
        </h1>
        <p>{user.username ? `Username ${user.username}` : "No username set"}</p>
      </section>

      <TabStrip label="User sections" current={tab}>
        {TABS.map(([key, name]) => (
          <Link
            key={key}
            href={usersHref({
              ...params,
              tab: key === "account" ? undefined : key,
            })}
            aria-current={tab === key ? "page" : undefined}
          >
            {name}
            {counts[key] ? (
              <span className="count-badge">{counts[key]}</span>
            ) : null}
          </Link>
        ))}
      </TabStrip>

      {tab === "access" || tab === "account" ? (
        <AccessReadiness
          userId={user.id}
          hasProtocol={grantedProfileIds.size > 0}
          hasServer={assignedServerIds.size > 0}
          missingProfileIds={profiles
            .filter((profile) => !grantedProfileIds.has(profile.id))
            .map((profile) => profile.id)}
          missingServerIds={servers
            .filter(
              (server) =>
                server.state === "active" && !assignedServerIds.has(server.id),
            )
            .map((server) => server.id)}
        />
      ) : null}

      {tab === "account" ? (
        <>
          <section className="status-card" aria-labelledby="details-title">
            <div className="status-card__head">
              <h2 id="details-title">Details</h2>
              {isErased(user.email) ? null : (
                <UserIdentityControl
                  key={`${user.email} ${user.username}`}
                  userId={user.id}
                  email={user.email}
                  username={user.username}
                />
              )}
            </div>
            <dl className="kv-grid">
              <div>
                <dt>Email</dt>
                <dd>{accountName(user.email)}</dd>
              </div>
              <div>
                <dt>Username</dt>
                <dd>{user.username ?? "—"}</dd>
              </div>
              <div>
                <dt>Created</dt>
                <dd>
                  <LocalTime value={user.createdAt} dateOnly />
                </dd>
              </div>
              <div>
                <dt>Activated</dt>
                <dd>
                  {user.activatedAt ? (
                    <LocalTime value={user.activatedAt} dateOnly />
                  ) : (
                    "—"
                  )}
                </dd>
              </div>
              {user.disabledAt ? (
                <div>
                  <dt>Disabled</dt>
                  <dd>
                    <LocalTime value={user.disabledAt} dateOnly />
                  </dd>
                </div>
              ) : null}
            </dl>
          </section>

          <section className="status-card" aria-labelledby="expiry-title">
            <h2 id="expiry-title">When access ends</h2>
            <ExpiryControl userId={user.id} initialExpiresAt={user.expiresAt} />
          </section>

          <section className="status-card" aria-labelledby="limit-title">
            <h2 id="limit-title">Devices allowed at once</h2>
            <DeviceLimitControl
              userId={user.id}
              initialLimit={user.deviceLimit}
            />
          </section>

          <section className="status-card" aria-labelledby="dns-title">
            <h2 id="dns-title">DNS</h2>
            <DnsProfileControl
              userId={user.id}
              initialProfile={user.dnsProfile}
            />
          </section>

          <section className="status-card" aria-labelledby="state-title">
            <h2 id="state-title">Account</h2>
            <div className="user-actions">
              {isErased(user.email) ? null : (
                <UserStatusControl userId={user.id} initialState={user.state} />
              )}
              <UserAccountActions
                userId={user.id}
                email={user.email}
                state={user.state}
              />
            </div>
          </section>
        </>
      ) : null}

      {tab === "devices" ? (
        <section className="status-card" aria-labelledby="devices-title">
          <h2 id="devices-title">Devices</h2>
          {devices.length === 0 ? (
            <p role="status">This user has no devices.</p>
          ) : (
            <div className="table-wrap table-wrap--wide">
              <table className="data-table" aria-label="Devices">
                <thead>
                  <tr>
                    <th scope="col">Name</th>
                    <th scope="col">Platform</th>
                    <th scope="col">Client version</th>
                    <th scope="col">State</th>
                    <th scope="col">Online</th>
                    <th scope="col">DNS</th>
                    <th scope="col">Actions</th>
                  </tr>
                </thead>
                <tbody>
                  {devices.map((device) => (
                    <DeviceRow
                      key={device.id}
                      userId={user.id}
                      device={device}
                    />
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </section>
      ) : null}

      {tab === "sessions" ? (
        <section className="status-card" aria-labelledby="sessions-title">
          <h2 id="sessions-title">Sessions</h2>
          {sessions.length === 0 ? (
            <p role="status">This user has no sessions.</p>
          ) : (
            <div className="table-wrap">
              <table className="data-table" aria-label="Sessions">
                <thead>
                  <tr>
                    <th scope="col">Device</th>
                    <th scope="col">State</th>
                    <th scope="col">Expires</th>
                    <th scope="col">Last seen</th>
                    <th scope="col">Actions</th>
                  </tr>
                </thead>
                <tbody>
                  {sessions.map((session) => (
                    <SessionRow
                      key={session.id}
                      userId={user.id}
                      session={session}
                      deviceName={
                        devices.find((d) => d.id === session.deviceId)?.name
                      }
                    />
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </section>
      ) : null}

      {tab === "access" ? (
        <>
          <section className="status-card" aria-labelledby="permissions-title">
            <h2 id="permissions-title">Permissions</h2>
            <PermissionsPanel
              key={`p${grantedProfileIds.size}`}
              userId={user.id}
              initialPermissions={permissions}
              profiles={profiles}
            />
          </section>

          <section className="status-card" aria-labelledby="assignments-title">
            <h2 id="assignments-title">Assignments</h2>
            <AssignmentsPanel
              key={`a${assignedServerIds.size}`}
              userId={user.id}
              initialAssignments={assignments}
              servers={servers}
            />
          </section>
        </>
      ) : null}

      {tab === "traffic" ? (
        <section className="status-card" aria-labelledby="traffic-title">
          <h2 id="traffic-title">Traffic allowance</h2>
          <TrafficAllowancePanel userId={user.id} initialAllowance={traffic} />
        </section>
      ) : null}
    </>
  );
}
