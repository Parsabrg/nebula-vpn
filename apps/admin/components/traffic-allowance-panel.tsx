"use client";

import { useState } from "react";
import { grantTrafficQuota, setTrafficRenewal } from "@/lib/users-actions";
import { formatBytes } from "@/lib/format-bytes";
import type { TrafficAllowance } from "@/lib/users";
import { Field, useFieldErrors } from "./field";
import { MutationButton } from "./mutation-button";
import { formatUtc, LocalTime } from "@/components/local-time";

const KIB = 1024;

/**
 * Binary units, matching what the servers count and what the app displays.
 * Mixing conventions is how a "1 GB" allowance becomes an argument about
 * seven per cent of it.
 */
const UNITS = [
  { label: "MB", bytes: KIB ** 2 },
  { label: "GB", bytes: KIB ** 3 },
  { label: "TB", bytes: KIB ** 4 },
] as const;

/** Gigabytes: the unit almost every plan is sold in. */
const DEFAULT_UNIT = UNITS[1];

/**
 * Granting an allowance, and showing what has been spent of it.
 *
 * A grant rather than an edit: whatever is entered here becomes the whole
 * allowance and the count starts again at zero. That is what lets an operator
 * type the size of the plan they sold instead of a running total they would
 * have to work out.
 */
export function TrafficAllowancePanel({
  userId,
  initialAllowance,
}: {
  userId: string;
  initialAllowance: TrafficAllowance;
}) {
  const [allowance, setAllowance] = useState(initialAllowance);
  const [amount, setAmount] = useState("100");
  const [unitLabel, setUnitLabel] = useState("GB");
  const [draftDay, setDraftDay] = useState(
    String(initialAllowance.renewalDay ?? 1),
  );
  const day = Number(draftDay);
  const dayError =
    Number.isInteger(day) && day >= 1 && day <= 31
      ? null
      : "Enter a day from 1 to 31.";
  const { shown, leave } = useFieldErrors();

  const unit =
    UNITS.find((candidate) => candidate.label === unitLabel) ?? DEFAULT_UNIT;
  const parsedAmount = Number(amount);
  // Number("") is 0, and a grant of 0 cuts the account off at once.
  const amountIsUsable =
    amount.trim() !== "" && Number.isFinite(parsedAmount) && parsedAmount >= 0;

  const isMetered = allowance.quotaBytes !== null;
  const isCutOff = allowance.exhaustedAt !== null;
  const renews = allowance.renewalDay !== null;

  return (
    <>
      <dl className="kv-grid">
        <div>
          <dt>Allowance</dt>
          <dd>
            {isMetered
              ? formatBytes(allowance.quotaBytes as number)
              : "Unmetered"}
          </dd>
        </div>
        <div>
          <dt>Used</dt>
          <dd>{formatBytes(allowance.usedBytes)}</dd>
        </div>
        <div>
          <dt>Remaining</dt>
          {/* No figure at all when unmetered. A dash rather than a number,
              because any number here would be an invented limit. */}
          <dd>
            {allowance.remainingBytes === null
              ? "—"
              : formatBytes(allowance.remainingBytes)}
          </dd>
        </div>
        {isMetered ? (
          <div>
            <dt>Starts again</dt>
            <dd>
              {allowance.renewsAt === null ? (
                "Only when you grant a new one"
              ) : (
                <>
                  Day {allowance.renewalDay} of each month, next{" "}
                  <time dateTime={allowance.renewsAt} className="nowrap">
                    {formatUtc(new Date(allowance.renewsAt))}
                  </time>
                </>
              )}
            </dd>
          </div>
        ) : null}
        <div>
          <dt>Transferred in total</dt>
          {/* Survives a grant, so a top-up does not look like the history
              was deleted. */}
          <dd>{formatBytes(allowance.lifetimeBytes)}</dd>
        </div>
      </dl>

      {isCutOff ? (
        <p role="status">
          This account ran out on{" "}
          {<LocalTime value={allowance.exhaustedAt as string} />} and its VPN
          credentials were revoked.{" "}
          {renews
            ? "It can connect again when the allowance starts again, or when you grant a new one."
            : "Granting a new allowance lets it connect again."}
        </p>
      ) : null}

      <div className="button-row">
        <MutationButton
          triggerLabel={isCutOff ? "Grant a new allowance" : "Change allowance"}
          triggerClassName="button button--primary"
          confirmTitle="Grant a traffic allowance"
          confirmLabel="Grant"
          confirmBody={
            <>
              <div className="field">
                <label htmlFor="traffic-quota-amount" className="field__label">
                  Allowance
                </label>
                <input
                  id="traffic-quota-amount"
                  type="number"
                  min="0"
                  step="any"
                  value={amount}
                  onChange={(event) => setAmount(event.target.value)}
                />
                <select
                  aria-label="Unit"
                  value={unitLabel}
                  onChange={(event) => setUnitLabel(event.target.value)}
                >
                  {UNITS.map((candidate) => (
                    <option key={candidate.label} value={candidate.label}>
                      {candidate.label}
                    </option>
                  ))}
                </select>
              </div>
              <p>
                This replaces the current allowance and the count starts again
                at zero. {formatBytes(allowance.usedBytes)} used so far will no
                longer count against it.
              </p>
            </>
          }
          action={() =>
            amountIsUsable
              ? grantTrafficQuota(userId, Math.round(parsedAmount * unit.bytes))
              : Promise.resolve({
                  ok: false as const,
                  code: "unknown" as const,
                  message: "Enter an amount, such as 100. 0 allows nothing.",
                })
          }
          onSuccess={(updated) => setAllowance(updated)}
        />

        {allowance.quotaBytes ? (
          <MutationButton
            triggerLabel={renews ? "Change renewal day" : "Renew every month"}
            triggerClassName="button"
            confirmTitle="Renew the allowance every month"
            confirmLabel="Save"
            confirmBody={
              <>
                <Field
                  label="Day of the month"
                  hint="From 1 to 31. A shorter month uses its last day."
                  error={shown("day", dayError)}
                >
                  {(control) => (
                    <input
                      {...control}
                      type="number"
                      min="1"
                      max="31"
                      step="1"
                      value={draftDay}
                      onBlur={leave("day")}
                      onChange={(event) => setDraftDay(event.target.value)}
                    />
                  )}
                </Field>
                <p>
                  On that day, at 00:00 UTC, the count starts again at zero with
                  the same {formatBytes(allowance.quotaBytes)}. Nothing changes
                  before then, and the date their access ends stays the same.
                </p>
              </>
            }
            action={() =>
              dayError === null
                ? setTrafficRenewal(userId, day)
                : Promise.resolve({
                    ok: false as const,
                    code: "unknown" as const,
                    message: dayError,
                  })
            }
            onSuccess={(updated) => setAllowance(updated)}
          />
        ) : null}

        {renews ? (
          <MutationButton
            triggerLabel="Stop renewing"
            triggerClassName="button"
            confirmTitle="Stop renewing every month"
            confirmLabel="Stop renewing"
            confirmBody={
              <p>
                They keep what is left of the current allowance. After that,
                only a new one from you lets them connect.
              </p>
            }
            action={() => setTrafficRenewal(userId, null)}
            onSuccess={(updated) => setAllowance(updated)}
          />
        ) : null}

        {isMetered ? (
          <MutationButton
            triggerLabel="Remove the limit"
            triggerClassName="button"
            confirmTitle="Make this account unmetered"
            confirmLabel="Remove limit"
            confirmBody={
              <p>
                This account will have no traffic limit at all. Its usage is
                still measured, and nothing will revoke its credentials for
                transferring too much.
                {renews ? " It also stops renewing every month." : ""}
              </p>
            }
            action={() => grantTrafficQuota(userId, null)}
            onSuccess={(updated) => setAllowance(updated)}
          />
        ) : null}
      </div>
    </>
  );
}
