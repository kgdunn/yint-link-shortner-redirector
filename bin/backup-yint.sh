#!/bin/bash
# Off-host backup of yint.org to AWS S3, following the literature and openmv
# backups on the same Hetzner host (same bucket, its own prefix and IAM user).
#
# Runs as `deploy` from cron. Each run:
#   1. dumps the Postgres database from the running yint-postgres container
#      to s3://$BACKUP_S3_BUCKET/yint/db/daily/db_yint-YYYY-MM-DD.sql.gz,
#      copied to db/monthly/ on the 1st and db/yearly/ on 1 January;
#   2. syncs ./static (the PDFs, videos and other linked files) to static/,
#      without --delete, so a local mistake never removes the off-host copy;
#      static/admin is skipped because collectstatic recreates it;
#   3. keeps the 15 newest daily and 12 newest monthly dumps; yearly is kept.
#
# The AWS keys live in .env.backup, not .env: .env is passed into both
# containers, and the web app has no reason to hold backup credentials.
#   AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_DEFAULT_REGION,
#   BACKUP_S3_BUCKET, BACKUP_S3_PREFIX (optional, defaults to "yint")
#
# Cron (deploy user), one hour after literature's 22:35:
#   35 23 * * *  /home/deploy/yint/bin/backup-yint.sh >> /home/deploy/yint/backup.log 2>&1

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_DIR"

set -a
# shellcheck disable=SC1091
source .env
# shellcheck disable=SC1091
source .env.backup
set +a

: "${BACKUP_S3_BUCKET:?BACKUP_S3_BUCKET must be set in .env.backup}"
: "${POSTGRES_DB:?POSTGRES_DB must be set in .env}"
: "${POSTGRES_USER:?POSTGRES_USER must be set in .env}"
BACKUP_S3_PREFIX="${BACKUP_S3_PREFIX:-yint}"

S3_BASE="s3://${BACKUP_S3_BUCKET}/${BACKUP_S3_PREFIX}"
TODAY="$(date -u +%F)"
DB_NAME="db_yint-${TODAY}.sql.gz"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

log() { echo "[backup-yint] $(date -u +%FT%TZ) $*"; }

log "starting; ${S3_BASE}"

# 1. Database dump from the running container (--clean lets a restore run
#    straight into an existing database).
docker compose -f docker-compose.prod.yml exec -T yint-postgres \
    pg_dump --no-owner --no-acl --clean --if-exists \
    -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
    | gzip -9 > "$TMP_DIR/$DB_NAME"
log "db dumped: $(du -h "$TMP_DIR/$DB_NAME" | cut -f1)"

aws s3 cp --only-show-errors "$TMP_DIR/$DB_NAME" "${S3_BASE}/db/daily/${DB_NAME}"
if [[ "$(date -u +%d)" == "01" ]]; then
    aws s3 cp --only-show-errors "${S3_BASE}/db/daily/${DB_NAME}" \
        "${S3_BASE}/db/monthly/db_yint-$(date -u +%Y-%m).sql.gz"
    log "promoted to monthly"
    if [[ "$(date -u +%m)" == "01" ]]; then
        aws s3 cp --only-show-errors "${S3_BASE}/db/daily/${DB_NAME}" \
            "${S3_BASE}/db/yearly/db_yint-$(date -u +%Y).sql.gz"
        log "promoted to yearly"
    fi
fi
log "db uploaded"

# 2. The linked files. No --delete (see header).
aws s3 sync --only-show-errors static "${S3_BASE}/static/" --exclude "admin/*"
log "static synced"

# 3. Retention, by S3 LastModified.
prune() {
    local prefix="$1" keep="$2"
    mapfile -t keys < <(
        aws s3api list-objects-v2 --bucket "$BACKUP_S3_BUCKET" \
            --prefix "${BACKUP_S3_PREFIX}/${prefix}" \
            --query 'reverse(sort_by(Contents,&LastModified))[].Key' \
            --output text 2>/dev/null | tr '\t' '\n'
    )
    local key removed=0
    for key in "${keys[@]:keep}"; do
        [[ -z "$key" || "$key" == "None" ]] && continue
        aws s3 rm --only-show-errors "s3://${BACKUP_S3_BUCKET}/${key}"
        removed=$((removed + 1))
    done
    log "prune ${prefix}: ${#keys[@]} found, ${removed} removed"
}
prune "db/daily/" 15
prune "db/monthly/" 12

log "done"
