"use client";

import { useSyncExternalStore } from "react";
import { useCurrentInView } from "./tab-strip";

function subscribe(onChange: () => void) {
  window.addEventListener("hashchange", onChange);
  return () => window.removeEventListener("hashchange", onChange);
}

/**
 * The Settings sections as a list of links. The page shows one section at a
 * time (the one in the address's #, else the first; CSS :target, so it works
 * before this script loads); this only marks the link of the one shown.
 */
export function SettingsNav({
  sections,
}: {
  sections: readonly (readonly [string, string])[];
}) {
  const hash = useSyncExternalStore(
    subscribe,
    () => window.location.hash.slice(1),
    () => "",
  );
  const shown = sections.some(([id]) => id === hash) ? hash : sections[0]?.[0];
  const strip = useCurrentInView<HTMLUListElement>(shown ?? "");
  return (
    <nav className="section-links" aria-label="Settings sections">
      {/* A phone's version of the list; the CSS shows one of the two. */}
      <div className="field section-picker">
        <label htmlFor="settings-section" className="field__label">
          Section
        </label>
        <select
          id="settings-section"
          value={shown}
          onChange={(event) => {
            window.location.hash = event.target.value;
          }}
        >
          {sections.map(([id, name]) => (
            <option key={id} value={id}>
              {name}
            </option>
          ))}
        </select>
      </div>
      <ul ref={strip}>
        {sections.map(([id, name]) => (
          <li key={id}>
            <a href={`#${id}`} aria-current={id === shown ? "true" : undefined}>
              {name}
            </a>
          </li>
        ))}
      </ul>
    </nav>
  );
}
