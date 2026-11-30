"use client";

import { useState } from "react";
import {
  type DeploymentSettings,
  saveDeploymentSettings,
} from "@/lib/settings-actions";
import { MutationButton } from "./mutation-button";

/**
 * Whether people may ask for an account, the device limit new accounts get,
 * and whether new servers get a DNS tunnel. Each change asks for a fresh code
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
  const open = settings.accountRequestsEnabled;
  const tunnel = settings.newServerDnsTunnel;

  return (
    <>
      <section className="status-card" aria-labelledby="requests-setting">
        <h2 id="requests-setting">Account requests</h2>
        <p className="status-card__desc">
          {open
            ? "Open: anyone with the app can ask for an account, and you approve each request on the Requests page."
            : "Closed: the app tells people this server takes no new requests. Accounts you create or have approved are not affected."}
        </p>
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
      </section>

      <section className="status-card" aria-labelledby="limit-setting">
        <h2 id="limit-setting">Devices for new accounts</h2>
        <p className="status-card__desc">
          Each account approved from now on may use{" "}
          <strong>{settings.defaultDeviceLimit}</strong>{" "}
          {settings.defaultDeviceLimit === 1 ? "device" : "devices"} at once. An
          account&apos;s own limit is changed on its user page.
        </p>
        <MutationButton
          triggerLabel="Change"
          triggerClassName="button"
          confirmTitle="Devices for new accounts"
          confirmLabel="Save"
          confirmBody={
            <div className="field">
              <label htmlFor="default-device-limit" className="field__label">
                Devices allowed at once
              </label>
              <input
                id="default-device-limit"
                type="number"
                min="1"
                max="100"
                step="1"
                value={draftLimit}
                onChange={(event) => setDraftLimit(event.target.value)}
              />
            </div>
          }
          action={() =>
            saveDeploymentSettings({
              ...settings,
              defaultDeviceLimit: Number(draftLimit),
            })
          }
          onSuccess={(saved) => {
            setSettings(saved);
            setDraftLimit(String(saved.defaultDeviceLimit));
          }}
        />
      </section>

      <section className="status-card" aria-labelledby="tunnel-setting">
        <h2 id="tunnel-setting">DNS tunnel for new servers</h2>
        <p className="status-card__desc">
          {tunnel
            ? "On: each server you add gets a DNS tunnel of its own (t-<server> beside the API's name), so it offers every protocol from the start. With a Cloudflare token its records are made too."
            : "Off: servers you add get no DNS tunnel; give one to a server under Servers, DNS tunnel."}{" "}
          Servers you already have keep theirs as they are.
        </p>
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
      </section>
    </>
  );
}
