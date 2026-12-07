import type { ReactNode } from "react";

/**
 * One setting on the Settings page: its title, a short intro, then the form
 * in one column and its buttons in a row. Every setting uses this, so they
 * all read the same way.
 */
export function SettingCard({
  id,
  title,
  intro,
  children,
}: {
  id: string;
  title: string;
  intro: ReactNode;
  children: ReactNode;
}) {
  return (
    <section
      className="status-card setting-card"
      id={id}
      aria-labelledby={`${id}-title`}
    >
      <h2 id={`${id}-title`}>{title}</h2>
      <p className="status-card__desc">{intro}</p>
      <div className="setting-card__body">{children}</div>
    </section>
  );
}
