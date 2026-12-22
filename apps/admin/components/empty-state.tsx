import type { ReactNode } from "react";

/** A full-width, honest explanation for a page with nothing behind it yet. */
export function EmptyState({
  title,
  children,
}: {
  title: string;
  children: ReactNode;
}) {
  return (
    <section className="empty-state" aria-labelledby="empty-state-title">
      <h2 id="empty-state-title">{title}</h2>
      <div className="empty-state__body">{children}</div>
    </section>
  );
}
