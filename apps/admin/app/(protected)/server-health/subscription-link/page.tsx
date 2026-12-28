import type { Metadata } from "next";
import { SubscriptionLinkControl } from "@/components/subscription-link-control";
import { getSubscriptionLink } from "@/lib/subscription-link";

export const metadata: Metadata = {
  title: "Subscription links",
};

export default async function SubscriptionLinkPage() {
  const { choice, options } = await getSubscriptionLink();

  return (
    <>
      <section
        className="page-heading"
        aria-labelledby="subscription-link-title"
      >
        <h1 id="subscription-link-title">Subscription links</h1>
        <p>
          People can make a link in the app for other VPN apps, such as those on
          iPhone and iPad. Those apps fetch it from the address chosen here.
          Where this server&apos;s own address and the CDN are blocked, a relay
          server passes the link on to here.
        </p>
      </section>
      <section className="status-card" aria-labelledby="subscription-choice">
        <h2 id="subscription-choice">Address</h2>
        <SubscriptionLinkControl choice={choice} options={options} />
      </section>
    </>
  );
}
