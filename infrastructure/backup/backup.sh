#!/bin/bash
# Daily encrypted backup: a full Postgres dump, /etc/nebula/secrets, the
# installation's generated state (the nebula-state volume: deployment secret,
# node CA, the control plane's agent identity) and the configuration in
# /etc/nebula, archived and age-encrypted to the operator's public key.
#
# Kept in $NEBULA_BACKUP_DIR (default /var/backups/nebula) for
# $NEBULA_BACKUP_KEEP_DAYS days, and also uploaded to an S3-compatible bucket
# (Backblaze B2 or another) when one is chosen -- in the admin panel
# (Settings > Backups), else by NEBULA_BACKUP_B2_BUCKET -- where copies older than
# $NEBULA_BACKUP_REMOTE_KEEP_DAYS (default 30) are deleted. Never decrypts anything; `install.sh
# --restore` does that, with the private key the operator kept.
#
# Run by infrastructure/systemd/nebula-backup.service, itself triggered by
# nebula-backup.timer -- see README.md.
set -euo pipefail

: "${NEBULA_BACKUP_AGE_RECIPIENT:?NEBULA_BACKUP_AGE_RECIPIENT is required}"
: "${POSTGRES_SUPERUSER:?POSTGRES_SUPERUSER is required (from /etc/nebula/compose.env)}"
: "${POSTGRES_SUPERUSER_PASSWORD:?POSTGRES_SUPERUSER_PASSWORD is required (from /etc/nebula/compose.env)}"
POSTGRES_DB="${POSTGRES_DB:?POSTGRES_DB is required (from /etc/nebula/compose.env)}"

COMPOSE_FILE="$(cd "$(dirname "$0")/../compose" && pwd)/production.yaml"
COMPOSE_ENV_FILE="/etc/nebula/compose.env"
SECRETS_DIR="/etc/nebula/secrets"
BACKUP_DIR="${NEBULA_BACKUP_DIR:-/var/backups/nebula}"
KEEP_DAYS="${NEBULA_BACKUP_KEEP_DAYS:-14}"
compose() { docker compose -f "$COMPOSE_FILE" --env-file "$COMPOSE_ENV_FILE" "$@"; }

timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

echo "[$timestamp] starting backup"

staging_dir="$work_dir/staging"
mkdir -p "$staging_dir/postgres" "$staging_dir/secrets" "$staging_dir/config"

compose exec -T -e PGPASSWORD="$POSTGRES_SUPERUSER_PASSWORD" postgres \
  pg_dump --username "$POSTGRES_SUPERUSER" --dbname "$POSTGRES_DB" \
  > "$staging_dir/postgres/postgres.sql"

cp -a "$SECRETS_DIR/." "$staging_dir/secrets/"

# Without this a restored server has a new node CA, cannot talk to its own
# agent, and has orphaned every enrolled node (found in a restore drill,
# 2026-10-26). Read through the API's image, which is already on the host.
volume="$(compose config --format json | python3 -c 'import json,sys; print(json.load(sys.stdin)["volumes"]["nebula-state"]["name"])')"
api_image="$(grep -m1 -- '-api$' <<<"$(compose config --images)" || true)"
docker run --rm --user 0 --entrypoint tar -v "$volume:/state:ro" "${api_image:-nebula-production-api}" \
  -C /state -cf - . > "$staging_dir/state.tar"

# The configuration answers and the agent's settings: the Hysteria2 password
# clients hold is in agent.env, and compose.env holds the database roles the
# dump's grants name.
for f in compose.env agent.env install.conf backup.env; do
  [ -f "/etc/nebula/$f" ] && cp -a "/etc/nebula/$f" "$staging_dir/config/"
done
# The resolver's settings (filters, upstreams), changed in AdGuard Home after
# the install; a restore puts them back where the installer looks.
if [ -f /etc/nebula/adguard/conf/AdGuardHome.yaml ]; then
  install -d -m 0700 "$staging_dir/config/adguard/conf"
  cp -a /etc/nebula/adguard/conf/AdGuardHome.yaml "$staging_dir/config/adguard/conf/"
fi

archive_file="$work_dir/nebula-backup-$timestamp.tar.gz"
tar -czf "$archive_file" -C "$staging_dir" .

encrypted_file="$work_dir/nebula-backup-$timestamp.tar.gz.age"
age --recipient "$NEBULA_BACKUP_AGE_RECIPIENT" --output "$encrypted_file" "$archive_file"

install -d -m 0700 "$BACKUP_DIR"
cp "$encrypted_file" "$BACKUP_DIR/"
find "$BACKUP_DIR" -name 'nebula-backup-*.tar.gz.age' -mtime +"$KEEP_DAYS" -delete

# Recorded only after the backup is stored (set -e stops before this on any
# failure), so the admin panel's "Last backup" is one that exists. Not fatal:
# a missing record shows there as overdue, the safe direction.
record() {
  compose exec -T -e PGPASSWORD="$POSTGRES_SUPERUSER_PASSWORD" postgres \
    psql --username "$POSTGRES_SUPERUSER" --dbname "$POSTGRES_DB" --quiet -c \
    "insert into audit_logs (id, actor_kind, target_kind, target_id, event_code, outcome, reason_code)
     values (gen_random_uuid(), 'system', 'setting', gen_random_uuid(), 'operation_changed', 'succeeded', '$1')" \
    || echo "[$timestamp] warning: could not record $1 in the audit log"
}

# The admin panel's choice when one is saved, over backup.env's; backup.env's
# when the API cannot be asked, so a backup never waits on the panel.
panel_key_id="" panel_secret=""
if panel="$(compose exec -T api nebula-api backup-settings 2>/dev/null)" \
  && chosen="$(printf '%s' "$panel" | python3 -c '
import json, shlex, sys
d = json.load(sys.stdin)
if d["saved"]:
    on = d["offsite"]
    for name, key in (("NEBULA_BACKUP_B2_BUCKET", "bucket"), ("NEBULA_BACKUP_B2_ENDPOINT", "endpoint"),
                      ("panel_key_id", "key_id"), ("panel_secret", "secret")):
        print(name + "=" + shlex.quote(d[key] if on else ""))
')"; then
  eval "$chosen"
else
  echo "[$timestamp] warning: the admin panel's backup settings could not be read; using backup.env"
fi

if [ -n "${NEBULA_BACKUP_B2_BUCKET:-}" ]; then
  : "${NEBULA_BACKUP_B2_ENDPOINT:?NEBULA_BACKUP_B2_ENDPOINT is required with a bucket}"
  if [ -n "$panel_key_id" ]; then
    AWS_ACCESS_KEY_ID="$panel_key_id" AWS_SECRET_ACCESS_KEY="$panel_secret"
  else
    # Raw-value secret files, since aws-cli only reads these two as env vars.
    AWS_ACCESS_KEY_ID="$(cat "${NEBULA_BACKUP_B2_KEY_ID_FILE:?}")"
    AWS_SECRET_ACCESS_KEY="$(cat "${NEBULA_BACKUP_B2_APPLICATION_KEY_FILE:?}")"
  fi
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
  aws s3 cp "$encrypted_file" "s3://$NEBULA_BACKUP_B2_BUCKET/$(basename "$encrypted_file")" \
    --endpoint-url "$NEBULA_BACKUP_B2_ENDPOINT"
  record backup_offsite_completed
fi
record backup_completed

echo "[$timestamp] backup complete: $BACKUP_DIR/$(basename "$encrypted_file")${NEBULA_BACKUP_B2_BUCKET:+ and the off-site bucket}"

# Off-site copies age out here too, not only by a bucket rule someone had
# to remember to add: docs/privacy.md promises 30 days (audit AUD-021). Run
# after the backup is stored and recorded; a failure fails the unit, so it
# shows, and the next night tries again. Names carry their UTC time, which
# sorts as text.
if [ -n "${NEBULA_BACKUP_B2_BUCKET:-}" ]; then
  remote_keep_days="${NEBULA_BACKUP_REMOTE_KEEP_DAYS:-30}"
  cutoff="nebula-backup-$(date -u -d "-$remote_keep_days days" +%Y%m%dT%H%M%SZ)"
  aws s3 ls "s3://$NEBULA_BACKUP_B2_BUCKET/" --endpoint-url "$NEBULA_BACKUP_B2_ENDPOINT" \
    | awk '{print $4}' | grep -E '^nebula-backup-[0-9]{8}T[0-9]{6}Z\.tar\.gz\.age$' \
    | while read -r name; do
        if [[ "$name" < "$cutoff" ]]; then
          aws s3 rm "s3://$NEBULA_BACKUP_B2_BUCKET/$name" --endpoint-url "$NEBULA_BACKUP_B2_ENDPOINT"
        fi
      done
fi
