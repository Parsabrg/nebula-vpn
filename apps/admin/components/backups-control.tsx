"use client";

import { useRouter } from "next/navigation";
import { useState } from "react";
import type { BackupSettings } from "@/lib/backups";
import type { BackupChoice } from "@/lib/backups-actions";
import { resetBackups, saveBackups } from "@/lib/backups-actions";
import { CheckRow, Field, useFieldErrors } from "./field";
import { LocalTime } from "./local-time";
import { MutationButton } from "./mutation-button";

function When({ at }: { at: string | null }) {
  return at === null ? "never" : <LocalTime value={at} />;
}

/** Where the nightly backup is copied off this server, or nowhere. */
export function BackupsControl({ initial }: { initial: BackupSettings }) {
  const router = useRouter();
  const [offsite, setOffsite] = useState(initial.offsite ?? false);
  const [bucket, setBucket] = useState(initial.bucket);
  const [endpoint, setEndpoint] = useState(initial.endpoint);
  const [keyId, setKeyId] = useState(initial.key_id);
  const [secret, setSecret] = useState("");

  const draft: BackupChoice = {
    offsite,
    bucket: bucket.trim(),
    endpoint: endpoint.trim(),
    key_id: keyId.trim(),
    secret,
  };
  const keepsSecret =
    initial.secret_saved && initial.key_id === draft.key_id && secret === "";
  const { shown, leave, revealAll } = useFieldErrors();
  const errors = {
    bucket: draft.bucket === "" ? "Enter the bucket's name." : null,
    endpoint: draft.endpoint.startsWith("https://")
      ? null
      : "Enter the endpoint's address, starting with https://.",
    keyId: draft.key_id === "" ? "Enter the key ID." : null,
    secret: secret !== "" || keepsSecret ? null : "Enter the key's secret.",
  };
  const ready =
    !offsite ||
    (Object.values(errors).every((error) => error === null) &&
      (keepsSecret || initial.key_ready));
  // Nothing saved here, yet backups reach a bucket: the installer's.
  const installerCopies = !initial.saved && initial.last_offsite !== null;
  // On, but the last backup did not reach the bucket.
  const missed =
    initial.offsite === true &&
    initial.last_backup !== null &&
    (initial.last_offsite === null ||
      initial.last_offsite < initial.last_backup);

  return (
    <>
      <p className="setting-note">
        Last backup: <When at={initial.last_backup} />
        <br />
        Last copy off this server: <When at={initial.last_offsite} />
      </p>
      {initial.saved ? null : (
        <p className="setting-note">
          {installerCopies
            ? "Backups are copied to the bucket chosen at install. To manage it here, tick the box and enter its details."
            : "Until saved here, the choice made at install applies."}
        </p>
      )}
      {missed ? (
        <p className="notice notice--warning" role="alert">
          The last backup was not copied to the bucket. Check the settings
          below; the alert email says what failed.
        </p>
      ) : null}
      <CheckRow checked={offsite} onChange={setOffsite}>
        Also copy each backup to a storage bucket
      </CheckRow>
      {offsite ? (
        <>
          <p className="setting-note">
            Any S3-compatible storage: Backblaze B2 (Buckets &gt; Create a
            Bucket, private, then Application Keys &gt; Add a New Application
            Key for that bucket), AWS S3, Cloudflare R2 and others. Copies older
            than 30 days are deleted from it.
          </p>
          <Field label="Bucket name" error={shown("bucket", errors.bucket)}>
            {(control) => (
              <input
                {...control}
                value={bucket}
                maxLength={63}
                onBlur={leave("bucket")}
                onChange={(event) => setBucket(event.target.value)}
              />
            )}
          </Field>
          <Field
            label="S3 endpoint"
            hint="Shown on the bucket's page, e.g. https://s3.eu-central-003.backblazeb2.com"
            error={shown("endpoint", errors.endpoint)}
          >
            {(control) => (
              <input
                {...control}
                type="url"
                value={endpoint}
                maxLength={300}
                onBlur={leave("endpoint")}
                onChange={(event) => setEndpoint(event.target.value)}
              />
            )}
          </Field>
          <Field label="Key ID" error={shown("keyId", errors.keyId)}>
            {(control) => (
              <input
                {...control}
                value={keyId}
                maxLength={128}
                autoComplete="off"
                onBlur={leave("keyId")}
                onChange={(event) => setKeyId(event.target.value)}
              />
            )}
          </Field>
          <Field
            label="Secret key"
            hint={
              keepsSecret
                ? "Saved (encrypted). Leave empty to keep it."
                : "Shown once by your provider when the key is made. Stored encrypted and never shown again."
            }
            error={shown("secret", errors.secret)}
          >
            {(control) => (
              <input
                {...control}
                type="password"
                value={secret}
                maxLength={256}
                autoComplete="new-password"
                onBlur={leave("secret")}
                onChange={(event) => setSecret(event.target.value)}
              />
            )}
          </Field>
          {!initial.key_ready && !keepsSecret ? (
            <p className="notice notice--warning" role="alert">
              This server has no key to encrypt the secret with yet. Run{" "}
              <code>sudo ./install.sh</code> once more on it, then save here.
            </p>
          ) : null}
        </>
      ) : installerCopies ? null : (
        <p className="notice notice--warning" role="alert">
          Backups stay on this server only: if it is lost, so are they.
        </p>
      )}
      <div className="button-row">
        {ready ? (
          <MutationButton
            triggerLabel="Save"
            triggerClassName="button button--primary"
            confirmTitle="Save backup settings"
            confirmLabel="Save"
            confirmDanger={!offsite}
            confirmBody={
              <p>
                {offsite
                  ? `From tonight's backup on, each one is also copied to ${draft.bucket}. If the copy fails, the alert email says so.`
                  : "Backups are kept on this server only. If it is lost, so are they."}
              </p>
            }
            action={() => saveBackups(draft)}
            onSuccess={() => {
              setSecret("");
              router.refresh();
            }}
          />
        ) : (
          <button
            type="button"
            className="button button--primary"
            onClick={revealAll}
          >
            Save
          </button>
        )}
        {initial.saved ? (
          <MutationButton
            triggerLabel="Use the installer's settings"
            triggerClassName="button"
            confirmTitle="Use the installer's settings again"
            confirmLabel="Use them"
            confirmBody={
              <p>
                The settings saved here, and their secret key, are deleted.
                Backups go where they were set to go when the server was
                installed.
              </p>
            }
            action={() => resetBackups()}
            onSuccess={() => router.refresh()}
          />
        ) : null}
      </div>
    </>
  );
}
