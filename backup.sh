#!/usr/bin/env bash
# PUP e-DocuServe: MySQL dump -> gzip -> (optional AES-256 encrypt) -> S3-compatible storage.
# Works with Cloudflare R2, Backblaze B2, AWS S3, etc. Exits non-zero on any failure
# so the run shows as failed in Railway.
set -Eeuo pipefail

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
trap 'log "FAILED at line $LINENO"' ERR

for v in MYSQLHOST MYSQLPORT MYSQLUSER MYSQLPASSWORD MYSQLDATABASE \
         S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY; do
  if [ -z "${!v:-}" ]; then log "Missing required variable: $v"; exit 2; fi
done

S3_PROVIDER="${S3_PROVIDER:-Other}"        # Cloudflare | Backblaze | AWS | Other
S3_PREFIX="${S3_PREFIX:-pup-e-docuserve}"
KEEP_DAILY="${KEEP_DAILY:-7}"
KEEP_WEEKLY="${KEEP_WEEKLY:-4}"

# rclone remote "bk" configured purely from environment variables
export RCLONE_CONFIG_BK_TYPE=s3
export RCLONE_CONFIG_BK_PROVIDER="$S3_PROVIDER"
export RCLONE_CONFIG_BK_ACCESS_KEY_ID="$S3_ACCESS_KEY_ID"
export RCLONE_CONFIG_BK_SECRET_ACCESS_KEY="$S3_SECRET_ACCESS_KEY"
export RCLONE_CONFIG_BK_NO_CHECK_BUCKET=true
# Railway buckets use virtual-host style URLs: set S3_FORCE_PATH_STYLE=false for them
export RCLONE_CONFIG_BK_FORCE_PATH_STYLE="${S3_FORCE_PATH_STYLE:-true}"
if [ -n "${S3_ENDPOINT:-}" ]; then export RCLONE_CONFIG_BK_ENDPOINT="$S3_ENDPOINT"; fi
if [ -n "${S3_REGION:-}" ];   then export RCLONE_CONFIG_BK_REGION="$S3_REGION"; fi
DEST="bk:${S3_BUCKET}/${S3_PREFIX}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Credentials go in a private temp file, not on the command line
umask 077
CNF="$WORK/client.cnf"
printf '[client]\nhost=%s\nport=%s\nuser=%s\npassword="%s"\n' \
  "$MYSQLHOST" "$MYSQLPORT" "$MYSQLUSER" "$MYSQLPASSWORD" > "$CNF"

STAMP="$(date -u +%Y%m%d-%H%M%S)"
FILE="${MYSQLDATABASE}-${STAMP}.sql.gz"
OUT="$WORK/$FILE"

log "Dumping ${MYSQLDATABASE} from ${MYSQLHOST}:${MYSQLPORT}"
mysqldump --defaults-extra-file="$CNF" \
  --single-transaction --quick --routines --triggers --events \
  --hex-blob --no-tablespaces --set-gtid-purged=OFF \
  --default-character-set=utf8mb4 \
  "$MYSQLDATABASE" | gzip -9 > "$OUT"

# Sanity checks: valid gzip, complete dump, not suspiciously small
gzip -t "$OUT"
if ! zcat "$OUT" | tail -n 5 | grep -q "Dump completed"; then
  log "Dump looks incomplete (no completion marker)"; exit 1
fi
SIZE="$(stat -c%s "$OUT")"
if [ "$SIZE" -lt 1024 ]; then log "Dump too small (${SIZE} bytes)"; exit 1; fi
TABLES="$(zcat "$OUT" | grep -c '^CREATE TABLE' || true)"
log "Dump OK: ${SIZE} bytes, ${TABLES} tables"

# Optional encryption (recommended: the data includes student records)
if [ -n "${BACKUP_PASSPHRASE:-}" ]; then
  openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt \
    -pass env:BACKUP_PASSPHRASE -in "$OUT" -out "$OUT.enc"
  rm -f "$OUT"; OUT="$OUT.enc"; FILE="$FILE.enc"
  log "Encrypted backup"
else
  log "WARNING: BACKUP_PASSPHRASE not set, uploading unencrypted"
fi

# Upload and verify it landed
rclone copyto "$OUT" "$DEST/daily/$FILE"
rclone lsf "$DEST/daily/" | grep -qxF "$FILE"
log "Uploaded daily/$FILE"

# Keep a weekly copy on Sundays (UTC)
if [ "$(date -u +%u)" = "7" ]; then
  rclone copyto "$DEST/daily/$FILE" "$DEST/weekly/$FILE"
  log "Saved weekly/$FILE"
fi

# Retention: names sort chronologically, so drop everything but the newest N
prune() {
  local dir="$1" keep="$2" f
  rclone lsf --files-only "$DEST/$dir/" | sort | head -n "-$keep" | while read -r f; do
    [ -n "$f" ] || continue
    log "Pruning $dir/$f"
    rclone deletefile "$DEST/$dir/$f"
  done
}
prune daily  "$KEEP_DAILY"
prune weekly "$KEEP_WEEKLY"

log "Backup finished successfully"
