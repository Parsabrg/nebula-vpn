"use client";

import { useId, useState, type MouseEvent, type ReactNode } from "react";

/** What a Field hands its control, to spread on the input or select. */
export interface FieldControlProps {
  id: string;
  "aria-describedby"?: string;
  "aria-invalid"?: true;
}

/**
 * A label, an optional hint under it, the control, and an error under the
 * control. The control gets the label's id, the hint and error through
 * aria-describedby, and aria-invalid while there is an error; the error is
 * announced as it appears.
 */
export function Field({
  label,
  hint,
  error,
  id: givenId,
  children,
}: {
  label: ReactNode;
  hint?: ReactNode;
  error?: string | null;
  id?: string;
  children: (control: FieldControlProps) => ReactNode;
}) {
  const autoId = useId();
  const id = givenId ?? autoId;
  const hintId = hint ? `${id}-hint` : null;
  const errorId = error ? `${id}-error` : null;
  const describedBy = [hintId, errorId].filter(Boolean).join(" ");
  return (
    <div className="field">
      <label className="field__label" htmlFor={id}>
        {label}
      </label>
      {hint ? (
        <p className="field__hint" id={hintId ?? undefined}>
          {hint}
        </p>
      ) : null}
      {children({
        id,
        ...(describedBy ? { "aria-describedby": describedBy } : {}),
        ...(error ? { "aria-invalid": true as const } : {}),
      })}
      {error ? (
        <p className="field__error" id={errorId ?? undefined} role="alert">
          {error}
        </p>
      ) : null}
    </div>
  );
}

/** A checkbox with its label beside it, on one line. */
export function CheckRow({
  checked,
  onChange,
  children,
}: {
  checked: boolean;
  onChange: (checked: boolean) => void;
  children: ReactNode;
}) {
  return (
    <label className="check-row">
      <input
        type="checkbox"
        checked={checked}
        onChange={(event) => onChange(event.target.checked)}
      />
      <span>{children}</span>
    </label>
  );
}

/**
 * When a form's errors show: a field's own once it is left, all of them
 * once Save is pressed (focus then moves to the first field in error), so
 * a screen reader hears one error at a time rather than every one at once.
 */
export function useFieldErrors() {
  const [left, setLeft] = useState<ReadonlySet<string>>(new Set());
  const [all, setAll] = useState(false);
  return {
    shown: (name: string, error: string | null) =>
      all || left.has(name) ? error : null,
    leave: (name: string) => () =>
      setLeft((before) =>
        before.has(name) ? before : new Set(before).add(name),
      ),
    revealAll: (event: MouseEvent<HTMLElement>) => {
      const card = event.currentTarget.closest("section") ?? document.body;
      setAll(true);
      requestAnimationFrame(() =>
        card.querySelector<HTMLElement>('[aria-invalid="true"]')?.focus(),
      );
    },
  };
}
