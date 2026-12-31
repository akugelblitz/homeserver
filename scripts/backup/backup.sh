#!/usr/bin/env bash
set -euo pipefail

# Weekly restic backup -> Cloudflare R2 for tars homeserver.
# Backs up ONLY irreplaceable state (excludes rebuildable caches, plugins, TSDB, Redis, Meilisearch).

ENV_FILE="${RESTIC_ENV_FILE:-/etc/restic/r2.env}"
if [[ ! -f "$ENV_FILE" ]]; then
  echo "ERROR: missing $ENV_FILE" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a

REPO_DIR="${REPO_DIR:-/home/aditya/homeserver}"
DATA_DIR="${DATA_DIR:-/srv/data}"
POSTGRES_CONTAINER="${POSTGRES_CONTAINER:-postgres}"
POSTGRES_USER="${POSTGRES_USER:-postgres}"

# Fixed staging path keeps restic snapshot paths consistent for deduplication & restores.
STAGE_DIR="/var/tmp/tars-backup-stage"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR/db" "$STAGE_DIR/sqlite" "$STAGE_DIR/env"
chmod 700 "$STAGE_DIR"
cleanup() {
  rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

notify_ok() {
  local title="$1"
  local msg="$2"
  if [[ -x /usr/local/bin/notify-local ]]; then
    /usr/local/bin/notify-local "${NTFY_LOCAL_TOPIC:-tars-events}" "$title" "$msg" "low" "floppy_disk" || true
  elif [[ -n "${NTFY_URL:-}" ]]; then
    local auth_args=()
    [[ -n "${NTFY_TOKEN:-}" ]] && auth_args=(-H "Authorization: Bearer ${NTFY_TOKEN}")
    curl -fsS --max-time 10 "${auth_args[@]}" \
      -H "Title: ${title}" -H "Priority: low" -d "$msg" "$NTFY_URL" >/dev/null || true
  fi
}

notify_fail() {
  local title="$1"
  local msg="$2"
  if [[ -x /usr/local/bin/notify-ntfy ]]; then
    /usr/local/bin/notify-ntfy "$title" "$msg" "high" "rotating_light" || true
  elif [[ -n "${NTFY_URL:-}" ]]; then
    local auth_args=()
    [[ -n "${NTFY_TOKEN:-}" ]] && auth_args=(-H "Authorization: Bearer ${NTFY_TOKEN}")
    curl -fsS --max-time 10 "${auth_args[@]}" \
      -H "Title: ${title}" -H "Priority: high" -d "$msg" "$NTFY_URL" >/dev/null || true
  fi
}

on_error() {
  local line="$1"
  echo "ERROR: backup failed at line $line" >&2
  notify_fail "tars backup FAILED" "Weekly restic backup failed at line $line on $(date -u +%Y-%m-%dT%H:%M:%SZ). Check: journalctl -u tars-backup.service"
}
trap 'on_error $LINENO' ERR

echo "[1/5] Dumping PostgreSQL ($POSTGRES_CONTAINER)..."
docker exec "$POSTGRES_CONTAINER" pg_dumpall -U "$POSTGRES_USER" | gzip -6 > "$STAGE_DIR/db/pg_dumpall.sql.gz"

echo "[2/5] Taking online SQLite snapshots..."
sqlite_snapshot() {
  local src="$1"
  local dst="$2"
  if [[ -f "$src" ]]; then
    python3 - "$src" "$dst" <<'PY'
import sqlite3, sys
src, dst = sys.argv[1], sys.argv[2]
s = sqlite3.connect(f"file:{src}?mode=ro", uri=True, timeout=30)
d = sqlite3.connect(dst)
s.backup(d)
d.close()
s.close()
PY
    echo "  -> snapped $src"
  else
    echo "  -> skipped (not found): $src"
  fi
}

sqlite_snapshot "$DATA_DIR/karakeep/db.db" "$STAGE_DIR/sqlite/karakeep.db"
sqlite_snapshot "$DATA_DIR/grafana/grafana.db" "$STAGE_DIR/sqlite/grafana.db"
sqlite_snapshot "$DATA_DIR/ntfy/user.db" "$STAGE_DIR/sqlite/ntfy-user.db"

echo "[3/5] Staging .env files..."
if [[ -f "$REPO_DIR/.env" ]]; then
  cp "$REPO_DIR/.env" "$STAGE_DIR/env/root.env"
fi
for f in "$REPO_DIR"/stacks/*/.env; do
  if [[ -f "$f" ]]; then
    stack="$(basename "$(dirname "$f")")"
    cp "$f" "$STAGE_DIR/env/${stack}.env"
  fi
done

echo "[4/5] Running restic backup..."
BACKUP_PATHS=(
  "$STAGE_DIR"
)
[[ -d "$DATA_DIR/authelia" ]] && BACKUP_PATHS+=("$DATA_DIR/authelia")
[[ -f "$DATA_DIR/traefik/certs/acme.json" ]] && BACKUP_PATHS+=("$DATA_DIR/traefik/certs/acme.json")

restic backup \
  --host tars \
  --tag weekly \
  --exclude '*.log' \
  --exclude 'cache.db' \
  --exclude 'queue.db' \
  "${BACKUP_PATHS[@]}"

echo "[5/5] Pruning old snapshots (keep 8 weekly, 6 monthly)..."
restic forget \
  --tag weekly \
  --keep-weekly 8 \
  --keep-monthly 6 \
  --prune

echo "Backup completed successfully at $(date -u +%Y-%m-%dT%H:%M:%SZ)."
notify_ok "tars backup OK" "Weekly restic backup to R2 succeeded at $(date -u +%Y-%m-%dT%H:%M:%SZ)."
