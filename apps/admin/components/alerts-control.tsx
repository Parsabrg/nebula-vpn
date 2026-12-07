"use client";

import { useRouter } from "next/navigation";
import { useState } from "react";
import type { AlertSettings } from "@/lib/alerts";
import { saveAlerts } from "@/lib/alerts-actions";
import { CheckRow, Field } from "./field";
import { MutationButton } from "./mutation-button";

const EMAIL = /^[^@\s,;<>]+@[^@\s,;<>.]+(?:\.[^@\s,;<>.]+)+$/;

/** Where alerts go and the traffic limit; one Save applies both. */
export function AlertsControl({ initial }: { initial: AlertSettings }) {
  const router = useRouter();
  const [mailed, setMailed] = useState(initial.alert_email !== "off");
  const [email, setEmail] = useState(
    initial.alert_email && initial.alert_email !== "off"
      ? initial.alert_email
      : "",
  );
  const [traffic, setTraffic] = useState(
    String(initial.traffic_gb_per_day ?? 300),
  );
  // Errors show once a field is left or Save is pressed, not while typing.
  const [checking, setChecking] = useState(false);

  const gb = Number(traffic);
  const trafficError =
    traffic.trim() !== "" && Number.isInteger(gb) && gb >= 0
      ? null
      : "Enter a whole number of GB, or 0 to turn it off.";
  const emailError =
    !mailed || EMAIL.test(email.trim())
      ? null
      : "Enter one email address, e.g. ops@example.org.";
  const ready = trafficError === null && emailError === null;

  return (
    <>
      {initial.alert_email === null ? (
        <p className="setting-note">
          Until saved here, the settings chosen at install apply.
        </p>
      ) : null}
      <CheckRow checked={mailed} onChange={setMailed}>
        Email me when something is wrong
      </CheckRow>
      {mailed ? (
        <Field label="Send alerts to" error={checking ? emailError : null}>
          {(control) => (
            <input
              {...control}
              type="email"
              value={email}
              maxLength={320}
              onBlur={() => setChecking(true)}
              onChange={(event) => setEmail(event.target.value)}
            />
          )}
        </Field>
      ) : (
        <p className="notice notice--warning" role="alert">
          Problems are still checked, but nobody is told. Turn this off only if
          something else watches the servers.
        </p>
      )}
      <Field
        label="Traffic alert (GB a day per server)"
        hint="A server moving more than this in a day, in and out, is reported: that is how strangers using a server show up. 0 turns it off. Applies to every server within 40 minutes."
        error={checking ? trafficError : null}
      >
        {(control) => (
          <input
            {...control}
            inputMode="numeric"
            value={traffic}
            onBlur={() => setChecking(true)}
            onChange={(event) => setTraffic(event.target.value)}
          />
        )}
      </Field>
      <div className="button-row">
        {ready ? (
          <MutationButton
            triggerLabel="Save"
            triggerClassName="button button--primary"
            confirmTitle="Save alert settings"
            confirmLabel="Save"
            confirmDanger={!mailed || gb === 0}
            confirmBody={
              <p>
                {mailed
                  ? `Alerts go to ${email.trim()}`
                  : "Alerts are not emailed"}
                {gb === 0
                  ? "; the traffic alert is off, so a server used by strangers goes unnoticed."
                  : `; a server above ${gb} GB a day is reported.`}
              </p>
            }
            action={() =>
              saveAlerts({
                alert_email: mailed ? email.trim() : "off",
                traffic_gb_per_day: gb,
              })
            }
            onSuccess={() => router.refresh()}
          />
        ) : (
          <button
            type="button"
            className="button button--primary"
            onClick={() => setChecking(true)}
          >
            Save
          </button>
        )}
      </div>
    </>
  );
}
