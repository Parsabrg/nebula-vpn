"use client";

import { useCallback, useEffect, useState } from "react";
import { type ActionResult, answered } from "@/lib/api/action-result";
import { endedSession } from "@/lib/end-session";
import {
  applyDnsRecords,
  checkDnsRecords,
  type DnsRecordApplied,
  type DnsRecordStatus,
  type DnsRecordsReport,
} from "@/lib/topology-actions";
import { CopyButton } from "./copy-button";
import { MutationButton } from "./mutation-button";

const PURPOSE: Record<DnsRecordStatus["purpose"], string> = {
  "control-plane": "Panel and API",
  server: "Server",
  cdn: "CDN route",
  "dns-tunnel": "DNS tunnel",
  mail: "Mail (DMARC)",
};

/** One line of what "Set up at Cloudflare" did. */
function appliedText(a: DnsRecordApplied): string {
  const done =
    a.change === "created"
      ? "created at Cloudflare"
      : a.change === "updated"
        ? "corrected at Cloudflare"
        : null;
  if (done === null) return a.detail;
  // A record's detail only repeats the change; a rule's says which rule.
  return a.detail === a.change ? done : `${done}: ${a.detail}`;
}

/**
 * The deployment's DNS records, each looked up live: what is missing or
 * wrong first, copyable for the DNS provider. DNS changes take minutes, so
 * "Check again" asks once more. With a Cloudflare token (install.sh
 * NEBULA_CLOUDFLARE_DNS_TOKEN) the panel makes them itself.
 */
export function DnsRecordsView() {
  const [items, setItems] = useState<DnsRecordStatus[] | null>(null);
  const [provider, setProvider] = useState<string | null>(null);
  const [applied, setApplied] = useState<DnsRecordApplied[]>([]);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(true);

  const show = useCallback((result: ActionResult<DnsRecordsReport>) => {
    setBusy(false);
    if (result.ok) {
      setItems(result.data.items);
      setProvider(result.data.provider);
      setError(null);
    } else if (!endedSession(result)) {
      setError(result.message);
    }
  }, []);

  useEffect(() => {
    void answered(checkDnsRecords()).then(show);
  }, [show]);

  const run = () => {
    setBusy(true);
    setApplied([]);
    void answered(checkDnsRecords()).then(show);
  };

  const toFix = (items ?? []).filter((item) => !item.ok);
  const asText = toFix
    .map(
      (r) =>
        `${r.name}  ${r.type}  ${r.value}  ${r.proxied ? "proxied" : "DNS only"}`,
    )
    .join("\n");

  return (
    <section
      className="status-card"
      aria-labelledby="dns-records-list-title"
      aria-live="polite"
      aria-busy={busy}
    >
      <h2 id="dns-records-list-title">Records</h2>
      {error && (
        <p className="field__error" role="alert">
          {error}
        </p>
      )}
      {items && (
        <p className="field__help">
          {items.length === 0
            ? "This deployment uses no names of its own."
            : toFix.length === 0
              ? "Every record is in place."
              : `${toFix.length} of ${items.length} need fixing at your DNS provider.`}
        </p>
      )}
      {applied.length > 0 && (
        <ul className="field__help">
          {applied.map((a, index) => (
            <li key={`${a.name}-${a.type}-${index}`}>
              {!a.ok ? "✗" : a.change ? "✓" : "·"} {a.type} {a.name}:{" "}
              {appliedText(a)}
            </li>
          ))}
        </ul>
      )}
      {items && items.length > 0 && (
        <div className="table-wrap table-wrap--wide">
          <table className="data-table">
            <thead>
              <tr>
                <th scope="col">State</th>
                <th scope="col">Name</th>
                <th scope="col">Type</th>
                <th scope="col">Points at</th>
                <th scope="col">Proxy</th>
                <th scope="col">For</th>
                <th scope="col">Now</th>
              </tr>
            </thead>
            <tbody>
              {[...toFix, ...items.filter((item) => item.ok)].map((r) => (
                <tr key={`${r.name}-${r.type}`}>
                  <td data-label="State" className={r.ok ? "is-ok" : "is-bad"}>
                    {r.ok ? "✓ OK" : "✗ Fix"}
                  </td>
                  <td data-label="Name" className="mono">
                    {r.name}
                  </td>
                  <td data-label="Type">{r.type}</td>
                  <td data-label="Points at" className="mono">
                    {r.value}
                  </td>
                  <td data-label="Proxy">
                    {r.proxied ? "Proxied" : "DNS only"}
                  </td>
                  <td data-label="For">{PURPOSE[r.purpose]}</td>
                  <td data-label="Now">{r.detail}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      <div className="button-row">
        {provider === "cloudflare" && (
          <MutationButton
            triggerLabel={
              toFix.length > 0
                ? "Fix them at Cloudflare"
                : "Set up again at Cloudflare"
            }
            triggerClassName={
              toFix.length > 0 ? "button button--primary" : "button"
            }
            confirmTitle="Set up the DNS records and CDN route at Cloudflare"
            confirmLabel={toFix.length > 0 ? "Fix them" : "Set up again"}
            confirmBody={
              <p>
                {toFix.length > 0
                  ? `Creates or corrects these ${toFix.length} records in your Cloudflare account. `
                  : ""}
                Also makes sure each CDN name has the rules it needs there (the
                server&apos;s port, gRPC, the certificate check) and that
                WebSocket is on. Records, rules and settings of your own are
                left alone. New records can take a few minutes to show up
                everywhere.
              </p>
            }
            action={applyDnsRecords}
            onSuccess={(data) => {
              setItems(data.items);
              setProvider(data.provider);
              setApplied(data.applied);
            }}
          />
        )}
        {toFix.length > 0 && (
          <CopyButton text={asText} label="Copy records to fix" />
        )}
        <button type="button" className="button" disabled={busy} onClick={run}>
          {busy ? "Checking…" : "Check again"}
        </button>
      </div>
    </section>
  );
}
