import type { Metadata } from "next";
import { Suspense } from "react";
import { DataTable } from "@/components/data-table";
import { RecoveryCodesRotate } from "@/components/recovery-codes-rotate";
import {
  ChangeOwnPassword,
  OwnPasskeys,
  ReplaceOwnAuthenticator,
} from "@/components/own-sign-in";
import { listPasskeys } from "@/lib/passkeys";
import { getSecurityStatus, type CheckStatus } from "@/lib/security";

export const metadata: Metadata = {
  title: "Security",
};

const STATUS_LABEL: Record<CheckStatus, string> = {
  ok: "OK",
  warning: "Warning",
  failing: "Failing",
  unknown: "Unknown",
};

/** The checks ask every server, so they stream in after the page. */
async function SecurityChecks() {
  const checks = await getSecurityStatus();
  const attention = checks.filter(
    (check) => check.status === "failing" || check.status === "warning",
  ).length;

  return (
    <section className="status-card" aria-labelledby="checks-title">
      <h2 id="checks-title">Security checks</h2>
      <p
        role="status"
        className={`notice ${attention === 0 ? "notice--success" : "notice--warning"}`}
      >
        {attention === 0
          ? "Nothing needs attention."
          : `${attention} ${attention === 1 ? "check needs" : "checks need"} attention.`}
      </p>
      <DataTable
        wide
        caption="Security checks"
        headers={["Check", "Status", "Detail", "Evidence (UTC)"]}
        emptyMessage="No checks were returned."
        rows={checks.map((check) => ({
          key: check.key,
          cells: [
            <strong key="check">{check.label}</strong>,
            <span key="status" className={`badge badge--check-${check.status}`}>
              {STATUS_LABEL[check.status]}
            </span>,
            <span key="detail" className="muted">
              {check.detail}
            </span>,
            check.observedAt
              ? new Date(check.observedAt)
                  .toISOString()
                  .replace("T", " ")
                  .slice(0, 19)
              : "—",
          ],
        }))}
      />
    </section>
  );
}

export default async function SecurityPage() {
  const passkeys = await listPasskeys();
  return (
    <>
      <section className="page-heading" aria-labelledby="security-title">
        <h1 id="security-title">Security</h1>
        <p>
          What Nebula can check by itself, read when this page loaded. Anything
          it cannot check says Unknown, never OK.
        </p>
      </section>

      <div className="columns">
        <div>
          <Suspense
            fallback={
              <section
                className="status-card loading-card"
                aria-labelledby="checks-title"
                aria-busy="true"
              >
                <h2 id="checks-title">Security checks</h2>
                <p role="status">Checking…</p>
              </section>
            }
          >
            <SecurityChecks />
          </Suspense>
        </div>
        <div>
          <section className="status-card" aria-labelledby="recovery-title">
            <h2 id="recovery-title">Your recovery codes</h2>
            <RecoveryCodesRotate />
          </section>

          <section className="status-card" aria-labelledby="own-password-title">
            <h2 id="own-password-title">Your password</h2>
            <ChangeOwnPassword />
          </section>

          <section className="status-card" aria-labelledby="own-mfa-title">
            <h2 id="own-mfa-title">Your authenticator</h2>
            <ReplaceOwnAuthenticator />
          </section>

          <section className="status-card" aria-labelledby="own-passkeys-title">
            <h2 id="own-passkeys-title">Your passkeys</h2>
            <p>
              Sign in with a passkey (fingerprint, face, or a security key) in
              place of the 6-digit code. Changes that need a fresh code still
              ask for one.
            </p>
            <OwnPasskeys initial={passkeys} />
          </section>
        </div>
      </div>
    </>
  );
}
