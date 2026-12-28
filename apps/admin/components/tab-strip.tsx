"use client";

import { type ReactNode, useEffect, useRef } from "react";

/** Scrolls a sideways strip so its aria-current link is in view: on a phone
 * the last tabs start past the screen's edge. Moves the strip only, never
 * the page. */
export function useCurrentInView<T extends HTMLElement>(current: string) {
  const strip = useRef<T>(null);
  useEffect(() => {
    const box = strip.current;
    const link = box?.querySelector("[aria-current]");
    if (!box || !link) return;
    const a = box.getBoundingClientRect();
    const b = link.getBoundingClientRect();
    box.scrollLeft += b.left + b.width / 2 - (a.left + a.width / 2);
  }, [current]);
  return strip;
}

/** A detail page's tabs, the current one always in view. */
export function TabStrip({
  label,
  current,
  children,
}: {
  label: string;
  current: string;
  children: ReactNode;
}) {
  const strip = useCurrentInView<HTMLElement>(current);
  return (
    <nav ref={strip} className="tabs" aria-label={label}>
      {children}
    </nav>
  );
}
