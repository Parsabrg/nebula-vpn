"use client";

import { useState } from "react";
import {
  grantPermission,
  grantPermissions,
  revokePermission,
} from "@/lib/access-actions";
import type { UserPermissionListItem } from "@/lib/access";
import type { ProtocolProfileListItem } from "@/lib/topology";
import { MutationButton } from "./mutation-button";
import { LocalTime } from "@/components/local-time";
import { label } from "@/lib/labels";

function upsertById<T extends { id: string }>(items: T[], item: T): T[] {
  const index = items.findIndex((current) => current.id === item.id);
  if (index === -1) {
    return [item, ...items];
  }
  const next = [...items];
  next[index] = item;
  return next;
}

export function PermissionsPanel({
  userId,
  initialPermissions,
  profiles,
}: {
  userId: string;
  initialPermissions: UserPermissionListItem[];
  profiles: ProtocolProfileListItem[];
}) {
  const [permissions, setPermissions] = useState(initialPermissions);
  const [selectedProfileId, setSelectedProfileId] = useState("");

  const grantedProfileIds = new Set(
    permissions
      .filter((permission) => permission.state === "enabled")
      .map((permission) => permission.protocolProfileId),
  );
  const grantableProfiles = profiles.filter(
    (profile) => !grantedProfileIds.has(profile.id),
  );
  const effectiveSelection = grantableProfiles.some(
    (profile) => profile.id === selectedProfileId,
  )
    ? selectedProfileId
    : (grantableProfiles[0]?.id ?? "");

  // With nothing granted, the notice above the tab's cards offers them all.
  const offerAll = initialPermissions.some(
    (permission) => permission.state === "enabled",
  );

  return (
    <>
      {permissions.length === 0 ? (
        <p role="status">This user has no protocol permissions.</p>
      ) : (
        <div className="table-wrap">
          <table className="data-table" aria-label="Permissions">
            <thead>
              <tr>
                <th scope="col">Profile</th>
                <th scope="col">State</th>
                <th scope="col">Granted</th>
                <th scope="col">Actions</th>
              </tr>
            </thead>
            <tbody>
              {permissions.map((permission) => (
                <tr key={permission.id}>
                  <td data-label="Profile">{permission.profileDisplayName}</td>
                  <td data-label="State">
                    <span className={`badge badge--${permission.state}`}>
                      {label(permission.state)}
                    </span>
                  </td>
                  <td data-label="Granted">
                    {<LocalTime value={permission.grantedAt} />}
                  </td>
                  <td data-label="Actions">
                    {permission.state === "enabled" ? (
                      <MutationButton
                        triggerLabel="Revoke"
                        triggerClassName="button button--danger"
                        confirmTitle={`Revoke ${permission.profileDisplayName}`}
                        confirmLabel="Revoke"
                        confirmBody={
                          <p>
                            This user will lose access to this protocol profile.
                          </p>
                        }
                        action={() =>
                          revokePermission(userId, permission.protocolProfileId)
                        }
                        onSuccess={(updated) =>
                          setPermissions((current) =>
                            upsertById(current, updated),
                          )
                        }
                      />
                    ) : (
                      "—"
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      {/* Mounted while anything is left to grant, including one: each grant
          that lands shrinks this list mid-action, and a button that
          unmounted at one-left would drop the error of a failure after it. */}
      {grantableProfiles.length > 0 ? (
        <div className="button-row">
          {offerAll ? (
            <MutationButton
              triggerLabel={`Grant all (${grantableProfiles.length})`}
              triggerClassName="button button--secondary"
              confirmTitle="Grant every protocol permission"
              confirmLabel="Grant all"
              confirmBody={
                <p>
                  This user will get access to{" "}
                  {grantableProfiles
                    .map((profile) => profile.displayName)
                    .join(", ")}
                  .
                </p>
              }
              action={() =>
                grantPermissions(
                  userId,
                  grantableProfiles.map((profile) => profile.id),
                )
              }
              onSuccess={(granted) =>
                setPermissions((current) =>
                  granted.reduce(
                    (list, permission) => upsertById(list, permission),
                    current,
                  ),
                )
              }
            />
          ) : null}
          <MutationButton
            triggerLabel="Grant permission"
            triggerClassName="button button--primary"
            confirmTitle="Grant protocol permission"
            confirmLabel="Grant"
            confirmBody={
              <div className="field">
                <label htmlFor="grant-profile-select" className="field__label">
                  Profile
                </label>
                <select
                  id="grant-profile-select"
                  value={effectiveSelection}
                  onChange={(event) => setSelectedProfileId(event.target.value)}
                >
                  {grantableProfiles.map((profile) => (
                    <option key={profile.id} value={profile.id}>
                      {profile.displayName}
                    </option>
                  ))}
                </select>
              </div>
            }
            action={() => grantPermission(userId, effectiveSelection)}
            onSuccess={(granted) =>
              setPermissions((current) => upsertById(current, granted))
            }
          />
        </div>
      ) : null}
    </>
  );
}
