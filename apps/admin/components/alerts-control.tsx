"use client";

import { useRouter } from "next/navigation";
import { useId, useState } from "react";
import type { AlertSettings } from "@/lib/alerts";
import { saveAlerts } from "@/lib/alerts-actions";
import { MutationButton } from "./mutation-button";

/** Where alerts go and the traffic limit; one Save applies both. */
export function AlertsControl({ initial }: { initial: AlertSettings }) {
  const router = useRouter();
  const emailId = useId();
  const trafficId = useId();
  const [mailed, setMailed] = useState(initial.alert_email !== "off");
  const [email, setEmail] = useState(
    initial.alert_email && initial.alert_email !== "off"
      ? initial.alert_email
      : "",
  );
  const [traffic, setTraffic] = useState(
    String(initial.traffic_gb_per_day ?? 300),
  );

  const gb = Number(traffic);
  const trafficOk = traffic.trim() !== "" && Number.isInteger(gb) && gb >= 0;
  const emailOk =
    !mailed ||
    /^[^@\s,;<>]+@[^@\s,;<>.]+(?:\.[^@\s,;<>.]+)+$/.test(email.trim());
  const ready = trafficOk && emailOk;

  return (
    <div className="auth-form">
      <p className="section-note">
        Every server is checked every 20 minutes: services down, certificates
        about to expire, a door a stranger could use, and traffic nobody
        accounts for.
        {initial.alert_email === null
          ? " Until saved here, the settings chosen at install apply."
          : ""}
      </p>
      <label className="relay-port">
        <input
          type="checkbox"
          checked={mailed}
          onChange={(event) => setMailed(event.target.checked)}
        />
        <span>Email me when something is wrong</span>
      </label>
      {mailed ? (
        <div className="field">
          <label className="field__label" htmlFor={emailId}>
            Send alerts to
          </label>
          <input
            id={emailId}
            type="email"
            value={email}
            maxLength={320}
            onChange={(event) => setEmail(event.target.value)}
          />
        </div>
      ) : (
        <p role="alert">
          Problems are still checked, but nobody is told. Turn this off only if
          something else watches the servers.
        </p>
      )}
      <div className="field">
        <label className="field__label" htmlFor={trafficId}>
          Traffic alert (GB a day per server)
        </label>
        <p className="field__hint" id={`${trafficId}-hint`}>
          A server moving more than this in a day, in and out, is reported: that
          is how strangers using a server show up. 0 turns it off. Applies to
          every server within 40 minutes.
        </p>
        <input
          id={trafficId}
          inputMode="numeric"
          aria-describedby={`${trafficId}-hint`}
          value={traffic}
          onChange={(event) => setTraffic(event.target.value)}
        />
      </div>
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
        <button type="button" className="button button--primary" disabled>
          Save
        </button>
      )}
    </div>
  );
}
