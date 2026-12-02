"use client";

import { useRouter } from "next/navigation";
import { useId, useState } from "react";
import type { BackupSettings } from "@/lib/backups";
import type { BackupChoice } from "@/lib/backups-actions";
import { resetBackups, saveBackups } from "@/lib/backups-actions";
import { MutationButton } from "./mutation-button";

function when(iso: string | null): string {
  return iso === null ? "never" : new Date(iso).toLocaleString();
}

/** Where the nightly backup is copied off this server, or nowhere. */
export function BackupsControl({ initial }: { initial: BackupSettings }) {
  const router = useRouter();
  const ids = {
    bucket: useId(),
    endpoint: useId(),
    keyId: useId(),
    secret: useId(),
  };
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
  const ready =
    !offsite ||
    (draft.bucket !== "" &&
      draft.endpoint.startsWith("https://") &&
      draft.key_id !== "" &&
      (secret !== "" || keepsSecret) &&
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
    <div className="auth-form">
      <p className="section-note">
        A backup is taken every night and kept on this server for 14 days. It is
        encrypted with your backup key first, so nobody holding a copy can read
        it.
      </p>
      <p>
        Last backup: {when(initial.last_backup)}
        <br />
        Last copy off this server: {when(initial.last_offsite)}
      </p>
      {initial.saved ? null : (
        <p className="section-note">
          {installerCopies
            ? "Backups are copied to the bucket chosen at install. To manage it here, tick the box and enter its details."
            : "Until saved here, the choice made at install applies."}
        </p>
      )}
      {missed ? (
        <p role="alert">
          The last backup was not copied to the bucket. Check the settings
          below; the alert email says what failed.
        </p>
      ) : null}
      <label className="relay-port">
        <input
          type="checkbox"
          checked={offsite}
          onChange={(event) => setOffsite(event.target.checked)}
        />
        <span>Also copy each backup to a storage bucket</span>
      </label>
      {offsite ? (
        <>
          <p className="field__hint">
            Any S3-compatible storage: Backblaze B2 (Buckets &gt; Create a
            Bucket, private; then Application Keys &gt; Add a New Application
            Key for that bucket), AWS S3, Cloudflare R2 and others. Copies older
            than 30 days are deleted from it.
          </p>
          <div className="field">
            <label className="field__label" htmlFor={ids.bucket}>
              Bucket name
            </label>
            <input
              id={ids.bucket}
              value={bucket}
              maxLength={63}
              onChange={(event) => setBucket(event.target.value)}
            />
          </div>
          <div className="field">
            <label className="field__label" htmlFor={ids.endpoint}>
              S3 endpoint
            </label>
            <p className="field__hint" id={`${ids.endpoint}-hint`}>
              Shown on the bucket&apos;s page, e.g.
              https://s3.eu-central-003.backblazeb2.com
            </p>
            <input
              id={ids.endpoint}
              type="url"
              aria-describedby={`${ids.endpoint}-hint`}
              value={endpoint}
              maxLength={300}
              onChange={(event) => setEndpoint(event.target.value)}
            />
          </div>
          <div className="field">
            <label className="field__label" htmlFor={ids.keyId}>
              Key ID
            </label>
            <input
              id={ids.keyId}
              value={keyId}
              maxLength={128}
              autoComplete="off"
              onChange={(event) => setKeyId(event.target.value)}
            />
          </div>
          <div className="field">
            <label className="field__label" htmlFor={ids.secret}>
              Secret key
            </label>
            <p className="field__hint" id={`${ids.secret}-hint`}>
              {keepsSecret
                ? "Saved (encrypted). Leave empty to keep it."
                : "Shown once by your provider when the key is made. Stored encrypted; never shown again."}
            </p>
            <input
              id={ids.secret}
              type="password"
              aria-describedby={`${ids.secret}-hint`}
              value={secret}
              maxLength={256}
              autoComplete="new-password"
              onChange={(event) => setSecret(event.target.value)}
            />
          </div>
          {!initial.key_ready && !keepsSecret ? (
            <p role="alert">
              This server has no key to encrypt the secret with yet. Run{" "}
              <code>sudo ./install.sh</code> once more on it, then save here.
            </p>
          ) : null}
        </>
      ) : installerCopies ? null : (
        <p role="alert">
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
          <button type="button" className="button button--primary" disabled>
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
    </div>
  );
}
