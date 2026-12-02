"use client";

import { useRouter } from "next/navigation";
import { useId, useState } from "react";
import type { CloudflareTokenState } from "@/lib/cloudflare";
import {
  resetCloudflareToken,
  saveCloudflareToken,
} from "@/lib/cloudflare-actions";
import { MutationButton } from "./mutation-button";

const SOURCE: Record<string, string> = {
  panel: "A token saved here is in use.",
  installer: "The token given to the installer is in use.",
};

/** The Cloudflare token the control plane makes DNS records with. */
export function CloudflareTokenControl({
  initial,
}: {
  initial: CloudflareTokenState;
}) {
  const router = useRouter();
  const id = useId();
  const [token, setToken] = useState("");
  const [zones, setZones] = useState<string[] | null>(null);
  const ready = token.trim().length >= 20 && initial.key_ready;

  return (
    <div className="auth-form">
      <p className="section-note">
        {initial.source
          ? SOURCE[initial.source]
          : "No token: the records below are made by hand at your DNS provider."}{" "}
        With a Cloudflare token the panel makes and corrects them itself, sets
        up the CDN route, and gives each new server its own name.
      </p>
      <div className="field">
        <label className="field__label" htmlFor={id}>
          {initial.source ? "Replace the token" : "Cloudflare API token"}
        </label>
        <p className="field__hint" id={`${id}-hint`}>
          Cloudflare dashboard &gt; My Profile &gt; API Tokens &gt; Create
          Token, for the domain this deployment uses, with Zone: Read, DNS:
          Edit, Origin Rules: Edit, Config Rules: Edit and Zone Settings: Edit.
          It is tried before it is saved, stored encrypted, and never shown
          again.
        </p>
        <input
          id={id}
          type="password"
          aria-describedby={`${id}-hint`}
          value={token}
          maxLength={400}
          autoComplete="off"
          onChange={(event) => setToken(event.target.value)}
        />
      </div>
      {!initial.key_ready ? (
        <p role="alert">
          This server has no key to encrypt a token with yet. Run{" "}
          <code>sudo ./install.sh</code> once more on it, then save here.
        </p>
      ) : null}
      <div className="button-row">
        {ready ? (
          <MutationButton
            triggerLabel="Try and save"
            triggerClassName="button button--primary"
            confirmTitle="Save the Cloudflare token"
            confirmLabel="Save"
            confirmBody={
              <p>
                The panel will change this deployment&apos;s DNS records with
                it. Saving is refused if Cloudflare does not accept it.
              </p>
            }
            action={() => saveCloudflareToken(token)}
            onSuccess={(data) => {
              setToken("");
              setZones(data.zones);
              router.refresh();
            }}
          />
        ) : (
          <button type="button" className="button button--primary" disabled>
            Try and save
          </button>
        )}
        {initial.source === "panel" ? (
          <MutationButton
            triggerLabel="Use the installer's token"
            triggerClassName="button"
            confirmTitle="Delete the saved token"
            confirmLabel="Delete it"
            confirmDanger
            confirmBody={
              <p>
                The token saved here is deleted. The installer&apos;s is used if
                the server has one; without one, DNS records are made by hand.
              </p>
            }
            action={() => resetCloudflareToken()}
            onSuccess={() => router.refresh()}
          />
        ) : null}
      </div>
      {zones ? (
        <p role="status">Saved. It can manage: {zones.join(", ")}.</p>
      ) : null}
    </div>
  );
}
