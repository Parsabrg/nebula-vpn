"use client";

import { useState } from "react";

export interface FilterField {
  name: string;
  label: string;
  type: "text" | "select";
  /** Stays in sight on a phone, where the others fold. */
  main?: boolean;
  options?: { value: string; label: string }[];
}

interface FilterBarProps {
  fields: FilterField[];
  values: Record<string, string | undefined>;
  /** Kept in the address when the form is sent, and not shown. */
  keep?: Record<string, string | undefined>;
}

/** A plain GET-navigating form: filtering works without any client JS. On a
 * phone the fields fold behind a button, so the list starts on the screen. */
export function FilterBar({ fields, values, keep = {} }: FilterBarProps) {
  const [open, setOpen] = useState(false);
  const used = fields.filter((field) => values[field.name]).length;
  const folded = fields.filter((f) => !f.main && values[f.name]).length;
  const hasMain = fields.some((field) => field.main);
  return (
    <form
      className="filter-bar"
      role="search"
      data-open={open ? "" : undefined}
      data-main={hasMain ? "" : undefined}
    >
      {Object.entries(keep).map(([name, value]) =>
        value ? (
          <input key={name} type="hidden" name={name} value={value} />
        ) : null,
      )}
      <button
        type="button"
        className="button filter-bar__toggle"
        aria-expanded={open}
        onClick={() => setOpen(!open)}
      >
        {folded > 0 ? `Filters (${folded} on)` : "Filters"}
      </button>
      {fields.map((field) => (
        <div
          className="field"
          key={field.name}
          data-main={field.main ? "" : undefined}
        >
          <label htmlFor={`filter-${field.name}`} className="field__label">
            {field.label}
          </label>
          {field.type === "select" ? (
            <select
              id={`filter-${field.name}`}
              name={field.name}
              defaultValue={values[field.name] ?? ""}
            >
              <option value="">Any</option>
              {field.options?.map((option) => (
                <option key={option.value} value={option.value}>
                  {option.label}
                </option>
              ))}
            </select>
          ) : (
            <input
              id={`filter-${field.name}`}
              name={field.name}
              type={field.main ? "search" : "text"}
              defaultValue={values[field.name] ?? ""}
            />
          )}
        </div>
      ))}
      <button type="submit" className="button button--secondary">
        Filter
      </button>
      {used > 0 ? (
        <a className="button button--ghost" href="?">
          Clear
        </a>
      ) : null}
    </form>
  );
}
