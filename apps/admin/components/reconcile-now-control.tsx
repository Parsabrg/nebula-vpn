"use client";

import { useRouter } from "next/navigation";
import { useState } from "react";
import {
  type ReconcileNowResult,
  type ReconciliationCounts,
  reconcileNow,
} from "@/lib/topology-actions";
import { MutationButton } from "./mutation-button";

/** One line an operator reads at a glance, e.g. "14 checked: 13 in sync, 1 repaired." */
export function describeReconciliation(result: ReconcileNowResult): string {
  const total = (key: keyof ReconciliationCounts) =>
    result.wireguard[key] + result.xray[key];
  const parts = [
    [total("inSync"), "in sync"],
    [total("repaired"), "repaired"],
    [total("repairFailed"), "repair failed"],
    [total("ambiguous"), "unclear"],
    [total("errored"), "could not be checked"],
  ]
    .filter(([count]) => count !== 0)
    .map(([count, label]) => `${count} ${label}`);
  return `${total("checked")} checked${parts.length ? `: ${parts.join(", ")}` : ""}.`;
}

/**
 * The scheduled sweep, run now -- for every live credential, or with
 * `targetId` for one. It repairs only what the sweep would repair on its own.
 */
export function ReconcileNowControl({ targetId }: { targetId?: string }) {
  const router = useRouter();
  const [summary, setSummary] = useState<string | null>(null);

  return (
    <>
      <MutationButton
        triggerLabel={targetId ? "Check again" : "Check now"}
        triggerClassName="button"
        confirmTitle={targetId ? "Check this key again" : "Check every key now"}
        confirmLabel="Check"
        confirmBody={
          <p>
            {targetId
              ? "Asks its server about this one key now. "
              : "Asks every running server about every key in use now. "}
            What is safe to repair is repaired; anything unclear is only noted,
            as in the automatic check every 15 minutes. The new checks show
            under &ldquo;Past key checks&rdquo;.
          </p>
        }
        action={() => reconcileNow(targetId)}
        onSuccess={(result) => {
          setSummary(describeReconciliation(result));
          // The history on this page is server-rendered; fetch it again.
          router.refresh();
        }}
      />
      {summary ? <span role="status"> {summary}</span> : null}
    </>
  );
}
