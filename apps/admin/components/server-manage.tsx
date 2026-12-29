"use client";

import { useRouter } from "next/navigation";
import { useState } from "react";
import { label } from "@/lib/labels";
import {
  DNS_TUNNEL_ENGINES,
  type DnsTunnelEngine,
} from "@/lib/dns-tunnel-engines";
import {
  renameServer,
  type ServerState,
  setDnsTunnel,
  setServerState,
} from "@/lib/topology-actions";
import { DnsTunnelStatusView } from "./dns-tunnel-status";
import { ServerForEveryone } from "./everyone-access-button";
import { Field } from "./field";
import { MutationButton } from "./mutation-button";

/** What each state does, said where the choice is made. */
const STATE_MEANING: Record<ServerState, string> = {
  active: "Offered to the app and takes new connections.",
  maintenance:
    "Leaves the app's server list and hands out no new keys. Devices that already have one can keep using it, and their traffic and revocations are still handled.",
  disabled:
    "Out of service: not offered, and every key is taken off it, so whoever is connected there is cut off. For a server being retired or rebuilt.",
};

const STATES: readonly ServerState[] = ["active", "maintenance", "disabled"];

/** Each DNS tunnel engine as the dialog names it, and its example name. */
const ENGINE_LABEL: Record<DnsTunnelEngine, [string, string]> = {
  cottendns: ["DNS tunnel: CottenDNS", "t1.example.org"],
  stormdns: ["DNS tunnel: StormDNS", "s1.example.org"],
  soar: ["DNS tunnel: Soar", "r1.example.org"],
};

const ENGINE_HINT =
  "Last-resort routes that still work when only DNS gets through (slow). Each engine needs its own name under your domain. You can add a second name after a comma as a backup (Soar uses only the first). Empty turns that engine off. Needs VLESS Encryption on this server.";

/**
 * A server's Manage dialog, as the design has it: the name shown in the
 * app, its state as three described choices, "Give every user this
 * server", and its DNS tunnel. Save applies them together; the step-up prompt
 * and the error, when there is one, come from MutationButton.
 */
export function ServerManage({
  serverId,
  code,
  name,
  country = null,
  state,
  dnsTunnels = {},
}: {
  serverId: string;
  code: string;
  name: string;
  /** Two-letter code the apps show a flag by; null when unset. */
  country?: string | null;
  state: string;
  /** Its DNS tunnel names by engine; an engine without names is off. */
  dnsTunnels?: Record<string, string[]>;
}) {
  const router = useRouter();
  const [draftName, setDraftName] = useState(name);
  const [draftCountry, setDraftCountry] = useState(country ?? "");
  const countryValid = /^([A-Za-z]{2})?$/.test(draftCountry.trim());
  const saved = Object.fromEntries(
    DNS_TUNNEL_ENGINES.map((engine) => [
      engine,
      (dnsTunnels[engine] ?? []).join(", "),
    ]),
  ) as Record<DnsTunnelEngine, string>;
  const [draftTunnels, setDraftTunnels] = useState(saved);
  const [draftState, setDraftState] = useState<ServerState>(
    STATES.includes(state as ServerState) ? (state as ServerState) : "active",
  );

  return (
    <MutationButton
      triggerLabel="Manage"
      triggerClassName="button button--small"
      confirmTitle={name}
      confirmLabel="Save"
      confirmBody={
        <div className="server-manage">
          <Field
            id={`server-name-${serverId}`}
            label="Name shown in the app"
            hint={`The server code (${code}) stays the same.`}
          >
            {(control) => (
              <input
                {...control}
                value={draftName}
                maxLength={96}
                onChange={(event) => setDraftName(event.target.value)}
              />
            )}
          </Field>
          <Field
            id={`server-country-${serverId}`}
            label="Country"
            hint="The two-letter code of the country it is in, such as US or FR, for the flag the app shows. Empty: the app reads the place from the name."
            error={countryValid ? null : "Two letters, such as FR, or empty."}
          >
            {(control) => (
              <input
                {...control}
                value={draftCountry}
                maxLength={2}
                autoCapitalize="characters"
                spellCheck={false}
                onChange={(event) =>
                  setDraftCountry(event.target.value.toUpperCase())
                }
              />
            )}
          </Field>
          <fieldset className="choice-list">
            <legend className="visually-hidden">State</legend>
            {STATES.map((option) => (
              <label
                key={option}
                className={`choice${draftState === option ? " is-selected" : ""}`}
              >
                <input
                  type="radio"
                  name={`server-state-${serverId}`}
                  value={option}
                  checked={draftState === option}
                  onChange={() => setDraftState(option)}
                />
                <span>
                  <strong>{label(option)}</strong>
                  <span>{STATE_MEANING[option]}</span>
                </span>
              </label>
            ))}
          </fieldset>
          {DNS_TUNNEL_ENGINES.map((engine, index) => (
            <div key={engine}>
              <Field
                id={`server-dns-${engine}-${serverId}`}
                label={ENGINE_LABEL[engine][0]}
                hint={index === 0 ? ENGINE_HINT : undefined}
              >
                {(control) => (
                  <input
                    {...control}
                    value={draftTunnels[engine]}
                    placeholder={ENGINE_LABEL[engine][1]}
                    maxLength={600}
                    onChange={(event) =>
                      setDraftTunnels((drafts) => ({
                        ...drafts,
                        [engine]: event.target.value,
                      }))
                    }
                  />
                )}
              </Field>
              {saved[engine] && draftTunnels[engine] === saved[engine] && (
                <DnsTunnelStatusView serverId={serverId} engine={engine} />
              )}
            </div>
          ))}
          <ServerForEveryone serverId={serverId} name={name} />
        </div>
      }
      action={async () => {
        const nextCountry = draftCountry.trim().toUpperCase();
        if (!countryValid) {
          return {
            ok: false as const,
            code: "unknown" as const,
            message: "The country is two letters, such as FR, or empty.",
          };
        }
        if (draftName.trim() !== name || nextCountry !== (country ?? "")) {
          const renamed = await renameServer(
            serverId,
            draftName,
            nextCountry !== (country ?? "") ? nextCountry : undefined,
          );
          if (!renamed.ok) return renamed;
        }
        for (const engine of DNS_TUNNEL_ENGINES) {
          if (draftTunnels[engine].trim() === saved[engine]) continue;
          const names = draftTunnels[engine]
            .split(",")
            .map((part) => part.trim())
            .filter(Boolean);
          const set = await setDnsTunnel(serverId, names, engine);
          if (!set.ok) return set;
        }
        if (draftState !== state) {
          const changed = await setServerState(serverId, draftState);
          if (!changed.ok) return changed;
        }
        return { ok: true as const, data: null };
      }}
      onSuccess={() => router.refresh()}
    />
  );
}
