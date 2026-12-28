"use client";

import { useRouter } from "next/navigation";
import { useState } from "react";
import { addRelay, removeRelay, setRelayReality } from "@/lib/relays-actions";
import { MutationButton } from "./mutation-button";

/** Carried by a relay only once turned on for it (RelayRealityToggle). */
export const REALITY_PROFILES = ["vless-reality-vision", "vless-reality-xhttp"];

export interface RelayServerOption {
  id: string;
  code: string;
  displayName: string;
}

export interface RelayProfileOption {
  code: string;
  displayName: string;
  /** Where it listens on its server; the relay forwards the same port. */
  port: number | null;
}

/**
 * A new relay: which server it leaves from (exit), which forwards to it
 * (via), the address people dial, and the port on the relay for each of the
 * exit's protocols to offer. Only the protocols given a port are offered.
 */
export function AddRelayForm({
  servers,
  profiles,
}: {
  servers: RelayServerOption[];
  profiles: RelayProfileOption[];
}) {
  const router = useRouter();
  const [name, setName] = useState("");
  const [exitId, setExitId] = useState(servers[0]?.id ?? "");
  const [viaId, setViaId] = useState(servers[1]?.id ?? "");
  const [host, setHost] = useState("");
  // Empty: a free port on the relay server is picked for each protocol
  // (never one in use there, or another relay's) within a minute.
  const startPorts = (): Record<string, string> =>
    Object.fromEntries(profiles.map((profile) => [profile.code, ""]));
  const [ports, setPorts] = useState<Record<string, string>>(startPorts);

  const chosen: Record<string, number> = {};
  let badPort: string | null = null;
  for (const [code, value] of Object.entries(ports)) {
    if (!value.trim()) continue;
    const port = Number(value);
    if (Number.isInteger(port) && port >= 1 && port <= 65535) {
      chosen[code] = port;
    } else {
      badPort = value.trim();
    }
  }
  const ready =
    name.trim() !== "" &&
    host.trim() !== "" &&
    exitId !== "" &&
    viaId !== "" &&
    exitId !== viaId &&
    badPort === null;

  return (
    <div className="auth-form">
      <div className="field">
        <label htmlFor="relay-name" className="field__label">
          Name in the app
        </label>
        <input
          id="relay-name"
          value={name}
          maxLength={96}
          placeholder="e.g. Main server via relay"
          onChange={(event) => setName(event.target.value)}
        />
      </div>
      <div className="field">
        <label htmlFor="relay-exit" className="field__label">
          Traffic leaves from (exit)
        </label>
        <select
          id="relay-exit"
          value={exitId}
          onChange={(event) => setExitId(event.target.value)}
        >
          {servers.map((server) => (
            <option key={server.id} value={server.id}>
              {server.displayName} ({server.code})
            </option>
          ))}
        </select>
      </div>
      <div className="field">
        <label htmlFor="relay-via" className="field__label">
          Forwarded by (the relay, the server users can reach)
        </label>
        <select
          id="relay-via"
          value={viaId}
          onChange={(event) => setViaId(event.target.value)}
        >
          {servers.map((server) => (
            <option key={server.id} value={server.id}>
              {server.displayName} ({server.code})
            </option>
          ))}
        </select>
      </div>
      <div className="field">
        <label htmlFor="relay-host" className="field__label">
          Relay&apos;s address people connect to
        </label>
        <input
          id="relay-host"
          value={host}
          maxLength={253}
          placeholder="e.g. 203.0.113.10"
          onChange={(event) => setHost(event.target.value)}
        />
      </div>
      <details className="field">
        <summary className="field__label">
          Choose ports yourself (optional)
        </summary>
        <p className="field__hint" id="relay-ports-hint">
          Leave these empty: every protocol the exit offers gets a free port on
          the relay&apos;s server, never one already in use there. A port typed
          here is used instead.
        </p>
        {profiles
          .filter((profile) => !REALITY_PROFILES.includes(profile.code))
          .map((profile) => (
            <label key={profile.code} className="relay-port">
              <span>{profile.displayName}</span>
              <input
                inputMode="numeric"
                aria-label={`Port for ${profile.displayName}`}
                aria-describedby="relay-ports-hint"
                value={ports[profile.code] ?? ""}
                onChange={(event) =>
                  setPorts({ ...ports, [profile.code]: event.target.value })
                }
              />
            </label>
          ))}
        <p className="field__hint">
          REALITY is not carried through a relay until turned on for it, once
          added.
        </p>
      </details>
      {exitId !== "" && exitId === viaId ? (
        <p role="alert">The exit and the relay must be different servers.</p>
      ) : null}
      {badPort !== null ? (
        <p role="alert">Not a port (1 to 65535): {badPort}</p>
      ) : null}
      {ready ? (
        <MutationButton
          triggerLabel="Add relay"
          triggerClassName="button button--primary"
          confirmTitle={`Add ${name.trim()}`}
          confirmLabel="Add"
          confirmBody={
            <p>
              The relay&apos;s server is set up by itself through its agent, and
              the relay appears in the app for everyone who may use the exit as
              soon as that server reports in, usually within a minute.
            </p>
          }
          action={() =>
            addRelay({
              displayName: name.trim(),
              exitServerId: exitId,
              viaServerId: viaId,
              host: host.trim(),
              ports: chosen,
            })
          }
          onSuccess={() => {
            setName("");
            setHost("");
            setPorts(startPorts());
            router.refresh();
          }}
        />
      ) : (
        <button type="button" className="button button--primary" disabled>
          Add relay
        </button>
      )}
    </div>
  );
}

/**
 * REALITY through a relay: off by default. A REALITY port answers anyone and
 * passes a stranger's connection on to its decoy site, so through a relay
 * every scanner on the internet costs the relay's server traffic.
 */
export function RelayRealityToggle({
  code,
  displayName,
  viaName,
  enabled,
}: {
  code: string;
  displayName: string;
  viaName: string;
  enabled: boolean;
}) {
  const router = useRouter();
  return enabled ? (
    <MutationButton
      triggerLabel="Stop carrying REALITY"
      triggerClassName="button"
      confirmTitle={`Stop REALITY through ${displayName}`}
      confirmLabel="Stop"
      confirmBody={
        <p>
          REALITY leaves this relay in the app; the other protocols stay.
          REALITY still works on the exit server directly.
        </p>
      }
      action={() => setRelayReality(code, false)}
      onSuccess={() => router.refresh()}
    />
  ) : (
    <MutationButton
      triggerLabel="Carry REALITY too"
      triggerClassName="button"
      confirmTitle={`Carry REALITY through ${displayName}?`}
      confirmLabel="Turn on anyway"
      confirmDanger
      confirmBody={
        <>
          <p>
            <strong>This can use a lot of {viaName}&apos;s traffic.</strong> A
            REALITY port answers anyone: a connection without a valid key is
            passed on to the decoy website, and through a relay that traffic
            crosses {viaName} both ways. Scanners find such ports within
            minutes; one relay measured about 19 GB a day of stranger traffic
            this way.
          </p>
          <p>
            Turn it on only if {viaName}&apos;s traffic is unmetered or large,
            and watch its traffic on the Servers page for the first days.
          </p>
        </>
      }
      action={() => setRelayReality(code, true)}
      onSuccess={() => router.refresh()}
    />
  );
}

/** Takes a relay added in this panel off the app's server list. */
export function RemoveRelayButton({
  code,
  displayName,
}: {
  code: string;
  displayName: string;
}) {
  const router = useRouter();
  return (
    <MutationButton
      triggerLabel="Remove"
      triggerClassName="button button--danger"
      confirmTitle={`Remove ${displayName}`}
      confirmLabel="Remove"
      confirmDanger
      confirmBody={
        <p>
          It leaves the app&apos;s server list. Its server keeps forwarding
          until relay.env is deleted there and install.sh is run again.
        </p>
      }
      action={() => removeRelay(code)}
      onSuccess={() => router.refresh()}
    />
  );
}
