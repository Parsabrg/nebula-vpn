import type { Metadata } from "next";
import Link from "next/link";
import { CdnControl } from "@/components/cdn-control";
import { getCdnSettings } from "@/lib/cdn";

export const metadata: Metadata = {
  title: "CDN and web hosts",
};

export default async function CdnPage() {
  const settings = await getCdnSettings();
  const origin = settings.origin ?? "https://<this server's name>:8445";
  const originHost = origin.replace(/^https:\/\//, "").replace(/:\d+$/, "");
  const vercel = JSON.stringify(
    { rewrites: [{ source: "/(.*)", destination: `${origin}/$1` }] },
    null,
    2,
  );
  const netlify = `/*  ${origin}/:splat  200!`;

  return (
    <>
      <section className="page-heading" aria-labelledby="cdn-title">
        <h1 id="cdn-title">CDN and web hosts</h1>
        <p>
          Other names apps can reach this server by when its own address is
          blocked. Each one forwards to the origin below; the app learns every
          name here on its next request and tries them in turn.
        </p>
      </section>

      <section className="status-card" aria-labelledby="cdn-routes">
        <h2 id="cdn-routes">Routes</h2>
        <CdnControl
          initial={{
            cdn_hosts: settings.cdn_hosts,
            other_cdn_hosts: settings.other_cdn_hosts,
            front_hosts: settings.front_hosts,
            cdn_ech: settings.cdn_ech,
            cdn_servers: settings.cdn_servers,
          }}
          sources={settings.sources}
          serverCodes={settings.server_codes}
        />
      </section>

      <section className="status-card" aria-labelledby="cdn-setup">
        <h2 id="cdn-setup">Setting one up</h2>
        <p>
          Origin: <code>{origin}</code>. It serves the app&apos;s requests at{" "}
          <code>/v1/</code> and XHTTP at <code>{settings.xhttp_path}</code>.
        </p>
        <h3>Cloudflare</h3>
        <p>
          With a Cloudflare API token the{" "}
          <Link href="/server-health/dns">DNS records</Link> page makes the
          name, its proxied record and its rules. Without one: a proxied A
          record to this server, an Origin Rule sending it to port{" "}
          {origin.match(/:(\d+)$/)?.[1] ?? "8445"}, SSL Full (strict), WebSocket
          and gRPC on.
        </p>
        <h3>Any other CDN</h3>
        <p>
          Create a site (pull zone) with the origin above, sending the Host
          header <code>{originHost}</code>, with WebSocket (and gRPC where the
          CDN has it) on and caching off. Point your name at the CDN as it tells
          you, then add the name under Other CDN names.
        </p>
        <h3>Vercel</h3>
        <p>
          A project holding only <code>vercel.json</code>:
        </p>
        <pre>{vercel}</pre>
        <h3>Netlify</h3>
        <p>
          A site holding only a <code>_redirects</code> file:
        </p>
        <pre>{netlify}</pre>
        <p>
          A free web-host plan has a monthly traffic allowance; every byte of
          XHTTP through it counts. The app moves to the next route when one
          stops answering.
        </p>
      </section>
    </>
  );
}
