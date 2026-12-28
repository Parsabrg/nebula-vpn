"use client";

/* eslint-disable jsx-a11y/no-redundant-roles, jsx-a11y/no-interactive-element-to-noninteractive-role --
   the roles are set on purpose: the phone layout changes the table parts'
   display, which drops their implicit roles in some screen readers. */

import type { ReactNode } from "react";

interface DataTableRow {
  key: string;
  cells: ReactNode[];
}

interface DataTableProps {
  caption: string;
  headers: string[];
  rows: DataTableRow[];
  emptyMessage: string;
  /** Columns holding numbers, set to the right as the design does. */
  numeric?: number[];
  /** Many columns: rows stack below a 56rem box instead of 40rem. */
  wide?: boolean;
  /**
   * On a phone, two short lines per row instead of one per column: the title
   * column (the first unless given) with the side column at its right, then
   * the others without their labels. Hidden ones are for the row's own page,
   * labelled ones keep their label.
   */
  phone?: {
    title?: number;
    side: number;
    hide?: number[];
    labelled?: number[];
  };
}

/** Which place a cell takes in a phone's short row. */
function phonePlace(
  phone: NonNullable<DataTableProps["phone"]>,
  index: number,
  cell: ReactNode,
) {
  if (index === (phone.title ?? 0)) return "title";
  if (index === phone.side) return "side";
  if (cell === "—" || phone.hide?.includes(index)) return "hide";
  return phone.labelled?.includes(index) ? "label" : "rest";
}

/**
 * A table; in a narrow box each row becomes a block of lines, each labelled with
 * its column's header (data-label). The roles are set out because CSS
 * display changes drop table semantics in some screen readers.
 */
export function DataTable({
  caption,
  headers,
  rows,
  emptyMessage,
  numeric = [],
  wide = false,
  phone,
}: DataTableProps) {
  if (rows.length === 0) {
    return <p role="status">{emptyMessage}</p>;
  }

  return (
    <div className={wide ? "table-wrap table-wrap--wide" : "table-wrap"}>
      <table className="data-table" aria-label={caption} role="table">
        <thead role="rowgroup">
          <tr role="row">
            {headers.map((header, index) => (
              <th
                scope="col"
                role="columnheader"
                key={header}
                className={numeric.includes(index) ? "num" : undefined}
              >
                {header || <span className="visually-hidden">Actions</span>}
              </th>
            ))}
          </tr>
        </thead>
        <tbody role="rowgroup">
          {rows.map((row) => (
            <tr key={row.key} role="row">
              {row.cells.map((cell, index) => (
                <td
                  key={headers[index]}
                  role="cell"
                  data-label={headers[index]}
                  data-phone={phone && phonePlace(phone, index, cell)}
                  className={numeric.includes(index) ? "num" : undefined}
                >
                  {cell}
                </td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
