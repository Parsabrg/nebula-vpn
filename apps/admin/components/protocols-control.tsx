"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useState } from "react";
import type { ServerProtocols, TlsPq } from "@/lib/protocols";
import {
  setServerCdn,
  setServerDnsUpstreams,
  setServerProtocols,
} from "@/lib/protocols-actions";
import { MutationButton } from "./mutation-button";

/** Each protocol as an administrator knows it. */
const NAMES: Record<string, string> = {
  grpc: "VLESS gRPC (TLS)",
  ws: "VLESS WebSocket (TLS)",
  tcp: "VLESS TCP (TLS)",
  hysteria: "Hysteria2 (UDP)",
  ss2022: "Shadowsocks-2022",
  vlessenc: "VLESS Encryption",
  vmess: "VMess raw + WebSocket (also uses the next port)",
  reality: "VLESS REALITY (also uses the next port)",
};

const JOB: Record<string, string> = {
  pending: "A change is waiting to be made on the server.",
  running:
    "The server is making the change. It takes a few minutes. Refresh to see when it is done.",
  done: "The last change was made. Moved ports reach apps the next time they load the server list.",
};

interface Row {
  on: boolean;
  port: string;
}

function validPort(value: string): boolean {
  return (
    /^[0-9]{1,5}$/.test(value) && Number(value) >= 1 && Number(value) <= 65535
  );
}

/** A server's protocols and ports: what install.sh --configure asks. */
export function ProtocolsControl({
  serverId,
  initial,
}: {
  serverId: string;
  initial: ServerProtocols;
}) {
  const router = useRouter();
  const [rows, setRows] = useState<Record<string, Row>>(() =>
    Object.fromEntries(
      initial.protocols.map((p) => [
        p.name,
        { on: p.enabled, port: String(p.port) },
      ]),
    ),
  );
  const [wg, setWg] = useState(String(initial.wg_port));
  const [hop, setHop] = useState(initial.hop);
  const [tlsPq, setTlsPq] = useState<TlsPq>(initial.tls_pq ?? "auto");
  const [bbr, setBbr] = useState<"on" | "off">(initial.bbr ?? "on");
  const [sent, setSent] = useState(false);
  const busy =
    initial.job !== null && ["pending", "running"].includes(initial.job.state);
  const valid =
    validPort(wg) &&
    /^(|[0-9]{4,5}-[0-9]{4,5})$/.test(hop) &&
    Object.values(rows).every((row) => !row.on || validPort(row.port));

  function update(name: string, change: Partial<Row>) {
    setRows((current) => {
      const row = current[name];
      return row ? { ...current, [name]: { ...row, ...change } } : current;
    });
  }

  const choice = () => ({
    protocols: Object.fromEntries(
      Object.entries(rows)
        .filter(([, row]) => row.on)
        .map(([name, row]) => [name, Number(row.port)]),
    ),
    wg_port: Number(wg),
    hop,
    ...(tlsPq !== (initial.tls_pq ?? "auto") ? { tls_pq: tlsPq } : {}),
    ...(initial.bbr && bbr !== initial.bbr ? { bbr } : {}),
  });

  return (
    <div className="auth-form">
      {initial.job ? (
        <p role={initial.job.state === "failed" ? "alert" : "status"}>
          {initial.job.state === "failed"
            ? `The last change was not made: ${initial.job.reason ?? "the installer stopped"}.`
            : JOB[initial.job.state]}
        </p>
      ) : null}
      {sent ? (
        <p role="status">
          Sent. The server is making the change. Refresh in a few minutes.
        </p>
      ) : null}
      <div className="table-wrap">
        <table className="data-table">
          <caption className="visually-hidden">Protocols</caption>
          <thead>
            <tr>
              <th scope="col">Protocol</th>
              <th scope="col">On</th>
              <th scope="col">Port</th>
            </tr>
          </thead>
          <tbody>
            {initial.protocols.map((p) => (
              <tr key={p.name}>
                <th scope="row">{NAMES[p.name] ?? p.name}</th>
                <td>
                  <input
                    type="checkbox"
                    aria-label={`${NAMES[p.name] ?? p.name} on`}
                    checked={rows[p.name]?.on ?? false}
                    onChange={(event) =>
                      update(p.name, { on: event.target.checked })
                    }
                  />
                </td>
                <td>
                  <input
                    aria-label={`${NAMES[p.name] ?? p.name} port`}
                    inputMode="numeric"
                    value={rows[p.name]?.port ?? ""}
                    disabled={p.port_fixed !== null}
                    maxLength={5}
                    size={6}
                    onChange={(event) =>
                      update(p.name, { port: event.target.value })
                    }
                  />
                  {p.port_fixed ? (
                    <span className="muted"> Fixed: {p.port_fixed}.</span>
                  ) : null}
                </td>
              </tr>
            ))}
            <tr>
              <th scope="row">VLESS XHTTP (TLS, through nginx)</th>
              <td>Always on</td>
              <td>
                {initial.xhttp_port}{" "}
                <span className="muted">
                  Changed only with sudo ./install.sh --configure.
                </span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <div className="field">
        <label className="field__label" htmlFor={`wg-${serverId}`}>
          WireGuard port (UDP, always on)
        </label>
        <input
          id={`wg-${serverId}`}
          inputMode="numeric"
          value={wg}
          maxLength={5}
          onChange={(event) => setWg(event.target.value)}
        />
      </div>
      <div className="field">
        <label className="field__label" htmlFor={`hop-${serverId}`}>
          Hysteria2 port hopping
        </label>
        <p className="field__hint" id={`hop-${serverId}-hint`}>
          A UDP range such as 20000-50000 that leads to Hysteria2, so a blocked
          port matters less. Empty for none.
        </p>
        <input
          id={`hop-${serverId}`}
          aria-describedby={`hop-${serverId}-hint`}
          value={hop}
          maxLength={11}
          placeholder="20000-50000"
          onChange={(event) => setHop(event.target.value)}
        />
      </div>
      <div className="field">
        <label className="field__label" htmlFor={`tls-pq-${serverId}`}>
          Post-quantum key exchange (HTTPS)
        </label>
        <p className="field__hint" id={`tls-pq-${serverId}-hint`}>
          For the panel, the API and the tunnels nginx carries (XHTTP, gRPC,
          WebSocket): the hybrid X25519MLKEM768 group, so traffic recorded today
          cannot be decrypted later by a quantum computer. Older clients still
          connect. Auto turns it on where the server&apos;s OpenSSL offers it
          (3.5 or later, as Ubuntu 26.04 ships).{" "}
          {initial.tls_pq_active
            ? "In use on this server now."
            : "Not in use on this server now."}
        </p>
        <select
          id={`tls-pq-${serverId}`}
          aria-describedby={`tls-pq-${serverId}-hint`}
          value={tlsPq}
          onChange={(event) => setTlsPq(event.target.value as TlsPq)}
        >
          <option value="auto">Auto (recommended)</option>
          <option value="on">On</option>
          <option value="off">Off</option>
        </select>
      </div>
      {initial.bbr ? (
        <div className="field">
          <label className="field__label" htmlFor={`bbr-${serverId}`}>
            Faster on weak connections (BBR)
          </label>
          <p className="field__hint" id={`bbr-${serverId}-hint`}>
            Keeps downloads fast where packets get lost, such as mobile data. It
            covers every protocol over TCP.{" "}
            {initial.bbr_active ? "Working now." : "Not working now."}
          </p>
          <select
            id={`bbr-${serverId}`}
            aria-describedby={`bbr-${serverId}-hint`}
            value={bbr}
            onChange={(event) => setBbr(event.target.value as "on" | "off")}
          >
            <option value="on">On (recommended)</option>
            <option value="off">Off</option>
          </select>
        </div>
      ) : null}
      <div className="button-row">
        {valid && !busy ? (
          <MutationButton
            triggerLabel="Apply on the server"
            triggerClassName="button button--primary"
            confirmTitle={`Change protocols on ${initial.server_code}`}
            confirmLabel="Apply"
            confirmBody={
              <>
                <p>
                  The server runs its installer with these settings: it opens
                  and closes ports and restarts its VPN services, so people
                  connected to it drop for a moment.
                </p>
                <p>
                  A moved port reaches apps the next time they load the server
                  list. Until then they try the old one. A protocol turned off
                  stops being offered here.
                </p>
              </>
            }
            action={() => setServerProtocols(serverId, choice())}
            onSuccess={() => {
              setSent(true);
              router.refresh();
            }}
          />
        ) : (
          <button type="button" className="button button--primary" disabled>
            Apply on the server
          </button>
        )}
      </div>
    </div>
  );
}

const CDN_PROBLEMS: Record<string, string> = {
  no_dns_provider:
    "To turn it on, save a Cloudflare token under Server health, DNS records.",
  agent_too_old:
    "To turn it on, update this server first: sudo ./install.sh --update.",
  grpc_port_moved: "To turn it on, move gRPC back to port 8447 above.",
};

/** A joined server's own name at Cloudflare: its backup route. */
export function ServerCdnControl({
  serverId,
  initial,
}: {
  serverId: string;
  initial: ServerProtocols;
}) {
  const router = useRouter();
  const cdn = initial.cdn;
  if (cdn === null) {
    return (
      <p className="muted">
        This server&apos;s CDN names are on the{" "}
        <Link href="/server-health/cdn">CDN page</Link>.
      </p>
    );
  }
  const on = cdn.host !== null;
  const busy =
    initial.job !== null && ["pending", "running"].includes(initial.job.state);
  return (
    <div className="auth-form">
      <p>
        A second way to this server, through Cloudflare, for networks that block
        its address. It works with XHTTP, WebSocket and gRPC. Which way apps try
        first is on the <Link href="/server-health/cdn">CDN page</Link>.
      </p>
      <p role="status">
        {!on
          ? "Off. Apps use this server's own address only."
          : cdn.ready
            ? `On: ${cdn.host}. The server answers there, and apps have it.`
            : `${cdn.host} does not answer yet, so apps do not have it. This can take a few minutes. Refresh to see.`}
      </p>
      {!on && cdn.problem ? (
        <p>{CDN_PROBLEMS[cdn.problem] ?? cdn.problem}</p>
      ) : null}
      <div className="button-row">
        {(!on || !cdn.ready) && !cdn.problem && !busy ? (
          <MutationButton
            triggerLabel={on ? "Set up again" : "Turn on"}
            triggerClassName="button button--primary"
            confirmTitle={`Cloudflare route for ${initial.server_code}`}
            confirmLabel="Set up"
            confirmBody={
              <p>
                This makes a name at Cloudflare and adds it to the server&apos;s
                certificate. The server runs its installer and restarts its VPN
                services, so people connected to it drop for a moment.
              </p>
            }
            action={() => setServerCdn(serverId, true)}
            onSuccess={() => router.refresh()}
          />
        ) : null}
        {on ? (
          <MutationButton
            triggerLabel="Turn off"
            triggerClassName="button"
            confirmTitle={`Turn off the Cloudflare route for ${initial.server_code}`}
            confirmLabel="Turn off"
            confirmBody={
              <p>
                Apps stop getting this route. Keep the name&apos;s record at
                Cloudflare: the server&apos;s certificate still covers it and
                could not be renewed without it.
              </p>
            }
            action={() => setServerCdn(serverId, false)}
            onSuccess={() => router.refresh()}
          />
        ) : null}
      </div>
    </div>
  );
}

/** One upstream as dnsproxy takes it, by address (the server checks again). */
const UPSTREAM =
  /^((https|h3):\/\/([0-9.]+|\[[0-9a-fA-F:.]+\])(:[0-9]{1,5})?\/[A-Za-z0-9._~/-]*|((tls|quic|tcp|udp):\/\/)?([0-9.]+|\[[0-9a-fA-F:.]+\])(:[0-9]{1,5})?)$/;

/** A joined server's resolver upstreams: install.sh's NEBULA_DNS_UPSTREAMS. */
export function DnsUpstreamsControl({
  serverId,
  initial,
}: {
  serverId: string;
  initial: ServerProtocols;
}) {
  const router = useRouter();
  const [text, setText] = useState((initial.dns_upstreams ?? []).join("\n"));
  const [sent, setSent] = useState(false);
  if (initial.dns_upstreams === null) {
    return (
      <p className="muted">
        This server answers its tunnels&apos; DNS with the main server&apos;s
        own resolver. Its upstreams are not changed here.
      </p>
    );
  }
  const upstreams = text
    .split("\n")
    .map((line) => line.trim())
    .filter(Boolean);
  const bad = upstreams.find((u) => !UPSTREAM.test(u));
  const busy =
    initial.job !== null && ["pending", "running"].includes(initial.job.state);
  const valid =
    upstreams.length >= 1 &&
    upstreams.length <= 8 &&
    bad === undefined &&
    new Set(upstreams).size === upstreams.length;
  const id = `dns-${serverId}`;
  return (
    <div className="auth-form">
      {sent ? (
        <p role="status">Sent. The resolver restarts with them in a moment.</p>
      ) : null}
      <div className="field">
        <label className="field__label" htmlFor={id}>
          Resolver upstreams
        </label>
        <p className="field__hint" id={`${id}-hint`}>
          One per line, by IP address, asked in parallel: for example
          https://1.1.1.1/dns-query or tcp://1.1.1.1:53. Where DNS over HTTPS
          and UDP are reset or forged, use tcp:// ones. Up to 8.
        </p>
        <textarea
          id={id}
          aria-describedby={`${id}-hint${bad ? ` ${id}-error` : ""}`}
          aria-invalid={bad !== undefined}
          rows={Math.max(3, upstreams.length + 1)}
          value={text}
          spellCheck={false}
          onChange={(event) => setText(event.target.value)}
        />
        {bad ? (
          <p className="field__error" id={`${id}-error`}>
            Not an upstream by address: {bad}
          </p>
        ) : null}
      </div>
      <div className="button-row">
        {valid && !busy ? (
          <MutationButton
            triggerLabel="Save upstreams"
            triggerClassName="button button--primary"
            confirmTitle={`Change DNS upstreams on ${initial.server_code}`}
            confirmLabel="Save"
            confirmBody={
              <p>
                The server&apos;s resolver restarts with these upstreams, and
                DNS pauses for a second for people connected to it. If it does
                not start with them, the old ones are put back.
              </p>
            }
            action={() => setServerDnsUpstreams(serverId, upstreams)}
            onSuccess={() => {
              setSent(true);
              router.refresh();
            }}
          />
        ) : (
          <button type="button" className="button button--primary" disabled>
            Save upstreams
          </button>
        )}
      </div>
    </div>
  );
}
