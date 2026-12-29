"use client";

import { useState } from "react";
import {
  type DeploymentSettings,
  saveDeploymentSettings,
} from "@/lib/settings-actions";
import { Field, useFieldErrors } from "./field";
import { MutationButton } from "./mutation-button";
import { SettingCard } from "./setting-card";

/**
 * Whether people may ask for an account, the device limit new accounts get,
 * whether new servers get a DNS tunnel, and whether daily traffic is kept. Each change asks for a fresh code
 * and is in the audit log.
 */
export function DeploymentSettingsForm({
  initial,
}: {
  initial: DeploymentSettings;
}) {
  const [settings, setSettings] = useState(initial);
  const [draftLimit, setDraftLimit] = useState(
    String(initial.defaultDeviceLimit),
  );
  const limit = Number(draftLimit);
  const limitError =
    Number.isInteger(limit) && limit >= 1 && limit <= 100
      ? null
      : "Enter a whole number from 1 to 100.";
  const { shown, leave } = useFieldErrors();
  const open = settings.accountRequestsEnabled;
  const tunnel = settings.newServerDnsTunnel;
  const daily = settings.dailyTraffic;

  return (
    <>
      <SettingCard
        id="requests"
        title="Account requests"
        intro={
          open
            ? "Open: anyone with the app can ask for an account, and you approve each request on the Requests page."
            : "Closed: the app tells people this server takes no new requests. Accounts you create or have approved are not affected."
        }
      >
        <div className="button-row">
          <MutationButton
            triggerLabel={open ? "Close requests" : "Open requests"}
            triggerClassName="button"
            confirmTitle={
              open ? "Close account requests" : "Open account requests"
            }
            confirmLabel={open ? "Close" : "Open"}
            confirmBody={
              <p>
                {open
                  ? "Nobody can ask for a new account until you open requests again. Requests already waiting stay on the Requests page."
                  : "Anyone with the app can ask for an account again."}
              </p>
            }
            action={() =>
              saveDeploymentSettings({
                ...settings,
                accountRequestsEnabled: !open,
              })
            }
            onSuccess={setSettings}
          />
        </div>
      </SettingCard>

      <SettingCard
        id="devices"
        title="Devices for new accounts"
        intro={
          <>
            Each account approved from now on may use{" "}
            <strong>{settings.defaultDeviceLimit}</strong>{" "}
            {settings.defaultDeviceLimit === 1 ? "device" : "devices"} at once.
            An account&apos;s own limit is changed on its user page.
          </>
        }
      >
        <div className="button-row">
          <MutationButton
            triggerLabel="Change"
            triggerClassName="button"
            confirmTitle="Devices for new accounts"
            confirmLabel="Save"
            confirmBody={
              <Field
                id="default-device-limit"
                label="Devices allowed at once"
                hint="From 1 to 100."
                error={shown("limit", limitError)}
              >
                {(control) => (
                  <input
                    {...control}
                    type="number"
                    min="1"
                    max="100"
                    step="1"
                    value={draftLimit}
                    onBlur={leave("limit")}
                    onChange={(event) => setDraftLimit(event.target.value)}
                  />
                )}
              </Field>
            }
            action={() =>
              limitError === null
                ? saveDeploymentSettings({
                    ...settings,
                    defaultDeviceLimit: limit,
                  })
                : Promise.resolve({
                    ok: false as const,
                    code: "unknown" as const,
                    message: limitError,
                  })
            }
            onSuccess={(saved) => {
              setSettings(saved);
              setDraftLimit(String(saved.defaultDeviceLimit));
            }}
          />
        </div>
      </SettingCard>

      <SettingCard
        id="dns-tunnel"
        title="DNS tunnel for new servers"
        intro={`${
          tunnel
            ? "On: each server you add gets a DNS tunnel of its own (t1, t2... beside the API's name), so it offers every protocol from the start. With a Cloudflare token its records are made too."
            : "Off: servers you add get no DNS tunnel. You can give one to a server under Servers, DNS tunnel."
        } Servers you already have keep theirs as they are.`}
      >
        <div className="button-row">
          <MutationButton
            triggerLabel={
              tunnel ? "Turn off for new servers" : "Turn on for new servers"
            }
            triggerClassName="button"
            confirmTitle="DNS tunnel for new servers"
            confirmLabel={tunnel ? "Turn off" : "Turn on"}
            confirmBody={
              <p>
                {tunnel
                  ? "Servers added from now on get no DNS tunnel."
                  : "Servers added from now on get a DNS tunnel of their own."}
              </p>
            }
            action={() =>
              saveDeploymentSettings({
                ...settings,
                newServerDnsTunnel: !tunnel,
              })
            }
            onSuccess={setSettings}
          />
        </div>
      </SettingCard>

      <SettingCard
        id="daily-traffic"
        title="Traffic per day"
        intro={
          daily
            ? "On: each server's total for each day is kept for 90 days and shown on Overview. It never says whose traffic it was, but on a server with one or two people the total is close to what one person used."
            : "Off: no daily totals are kept. Turned on, Overview shows how much each server carried each day, for the last 90 days."
        }
      >
        <div className="button-row">
          <MutationButton
            triggerLabel={daily ? "Turn off and delete" : "Turn on"}
            triggerClassName={daily ? "button button--danger" : "button"}
            confirmTitle={
              daily ? "Turn off and delete daily traffic" : "Keep daily traffic"
            }
            confirmLabel={daily ? "Turn off and delete" : "Turn on"}
            confirmBody={
              <p>
                {daily
                  ? "Every daily total kept so far is deleted, and this cannot be undone. Backups already made still hold them until they expire, within 30 days. Allowances and each account's usage are not affected."
                  : "From now on each server's total for each day is kept for 90 days: only the amount, not whose it was or where it went. On a server with one or two people that is close to what one person used."}
              </p>
            }
            action={() => saveDeploymentSettings(settings, !daily)}
            onSuccess={setSettings}
          />
        </div>
      </SettingCard>
    </>
  );
}
