"use client";

import { useRouter } from "next/navigation";
import { useId, useState } from "react";
import type { CdnChoices } from "@/lib/cdn-actions";
import { saveCdnSettings } from "@/lib/cdn-actions";
import { MutationButton } from "./mutation-button";

/** One name per line or comma; blank lines dropped. */
export function parseNames(text: string): string[] {
  return text
    .split(/[\s,]+/)
    .map((name) => name.trim().toLowerCase())
    .filter(Boolean);
}

function NamesField({
  label,
  hint,
  value,
  onChange,
  source,
}: {
  label: string;
  hint: string;
  value: string;
  onChange: (value: string) => void;
  source: string | undefined;
}) {
  const id = useId();
  return (
    <div className="field">
      <label className="field__label" htmlFor={id}>
        {label}
      </label>
      <p className="field__hint" id={`${id}-hint`}>
        {hint}
        {source === "environment"
          ? " (From the server's settings file until saved here.)"
          : ""}
      </p>
      <textarea
        id={id}
        aria-describedby={`${id}-hint`}
        rows={2}
        spellCheck={false}
        autoCapitalize="off"
        value={value}
        placeholder="One name per line"
        onChange={(event) => onChange(event.target.value)}
      />
    </div>
  );
}

/** Edit the CDN and web-host routes; one Save applies them all. */
export function CdnControl({
  initial,
  sources,
  serverCodes,
}: {
  initial: CdnChoices;
  sources: Record<string, string>;
  serverCodes: string[];
}) {
  const router = useRouter();
  const echId = useId();
  const [cloudflare, setCloudflare] = useState(initial.cdn_hosts.join("\n"));
  const [other, setOther] = useState(initial.other_cdn_hosts.join("\n"));
  const [fronts, setFronts] = useState(initial.front_hosts.join("\n"));
  const [ech, setEch] = useState(initial.cdn_ech);
  const [servers, setServers] = useState<string[]>(initial.cdn_servers);

  const draft: CdnChoices = {
    cdn_hosts: parseNames(cloudflare),
    other_cdn_hosts: parseNames(other),
    front_hosts: parseNames(fronts),
    cdn_ech: ech.trim(),
    cdn_servers: servers,
  };
  const changed = JSON.stringify(draft) !== JSON.stringify(initial);
  const total =
    draft.cdn_hosts.length +
    draft.other_cdn_hosts.length +
    draft.front_hosts.length;

  return (
    <div className="auth-form">
      <NamesField
        label="Cloudflare names"
        hint="Proxied through Cloudflare. With a Cloudflare token the DNS records page makes them and their rules; Cloudflare's ECH below applies to these only."
        value={cloudflare}
        onChange={setCloudflare}
        source={sources.cdn_hosts}
      />
      <NamesField
        label="Other CDN names"
        hint="Any other CDN, set up by you to send its requests to the origin below. WebSocket, XHTTP and gRPC are offered through them; the app tries each."
        value={other}
        onChange={setOther}
        source={sources.other_cdn_hosts}
      />
      <NamesField
        label="Web hosts (Vercel, Netlify)"
        hint="A site whose rewrite forwards to the origin below. Only XHTTP and the app's own requests cross a web host."
        value={fronts}
        onChange={setFronts}
        source={sources.front_hosts}
      />
      <div className="field">
        <label className="field__label" htmlFor={echId}>
          Encrypted Client Hello (Cloudflare names only)
        </label>
        <p className="field__hint" id={`${echId}-hint`}>
          Hides the name from the network. Cloudflare&apos;s is
          cloudflare-ech.com+udp://1.1.1.1; empty turns it off.
        </p>
        <input
          id={echId}
          aria-describedby={`${echId}-hint`}
          spellCheck={false}
          autoCapitalize="off"
          value={ech}
          onChange={(event) => setEch(event.target.value)}
        />
      </div>
      {serverCodes.length > 1 ? (
        <fieldset className="field" aria-describedby={`${echId}-servers-hint`}>
          <legend className="field__label">Servers behind these names</legend>
          <p className="field__hint" id={`${echId}-servers-hint`}>
            The servers the names reach. None ticked: every server, which is
            only right when they all answer behind the same names.
          </p>
          {serverCodes.map((code) => (
            <label key={code} className="check-row">
              <input
                type="checkbox"
                checked={servers.includes(code)}
                onChange={(event) =>
                  setServers(
                    event.target.checked
                      ? [...servers, code]
                      : servers.filter((value) => value !== code),
                  )
                }
              />
              <span>{code}</span>
            </label>
          ))}
        </fieldset>
      ) : null}
      {changed ? (
        <MutationButton
          triggerLabel="Save"
          triggerClassName="button button--primary"
          confirmTitle="Save the CDN routes"
          confirmLabel="Save"
          confirmBody={
            <p>
              {total === 0
                ? "No CDN or web host: apps reach this server only by its own address."
                : `Apps get ${total} route${total === 1 ? "" : "s"} besides this server's own address, from their next request.`}{" "}
              A name that does not forward to the origin leaves the apps that
              try it with nothing; check it first.
            </p>
          }
          action={() => saveCdnSettings(draft)}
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
