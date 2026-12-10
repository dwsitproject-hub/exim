#!/usr/bin/env bash
# Remove everything the pilot created on this server. Destructive: it asks you to type the pilot database name.
#
#   ./cleanup.sh be [--remove-settings]    # backend server: containers, images, dumps, the pilot DATABASE
#   ./cleanup.sh fe [--remove-settings]    # frontend server: containers, images
#
# Only touches: docker projects eos-pilot-be / eos-pilot-fe, images eos-backend / eos-frontend, the dumps and
# results folders, the database named in backend.env (must be eos_pilot*), and /opt/eos-pilot with --remove-settings.

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROLE="${1:-}"; role_ok "$ROLE"
REMOVE_SETTINGS=0; [[ "${2:-}" == "--remove-settings" ]] && REMOVE_SETTINGS=1
[[ -f "$PILOT_DIR/compose.env" ]] || die "$PILOT_DIR/compose.env not found; nothing to clean here"

DB=""; URL=""
if [[ "$ROLE" == "be" ]]; then
  URL="$(env_get "$PILOT_DIR/backend.env" DATABASE_URL)"
  DB="$(db_name "$URL")"
  [[ "$DB" == eos_pilot* || "$DB" == eos_staging* || ( -n "$(env_get "$PILOT_DIR/compose.env" STAGING_DB_NAME)" && "$DB" == "$(env_get "$PILOT_DIR/compose.env" STAGING_DB_NAME)" ) ]] || die "refusing: backend.env points at '$DB', not an eos_pilot* or eos_staging* database"
  if [[ "$DB" == eos_pilot* ]]; then
    printf 'This will DROP database "%s" on %s and remove the pilot containers, images and dumps.\n' "$DB" "$(db_hostport "$URL" | tr ' ' ':')"
  else
    printf 'Staging database "%s" is NOT dropped. This removes the pilot containers, images and dumps only.\n' "$DB"
  fi
  read -r -p "Type the database name to confirm: " typed
  [[ "$typed" == "$DB" ]] || die "name did not match; nothing was removed"
else
  read -r -p "Remove the pilot frontend container and image? Type 'yes': " typed
  [[ "$typed" == "yes" ]] || die "nothing was removed"
fi

log "stopping and removing the $ROLE containers and network"
dc "$ROLE" down --remove-orphans --volumes || true
if [[ "$ROLE" == "be" ]]; then
  log "removing images eos-backend:*"
  docker images --format '{{.Repository}}:{{.Tag}}' | grep '^eos-backend:' | xargs -r docker rmi -f || true
  if [[ "$DB" == eos_pilot* ]]; then
    log "dropping database $DB"
    ADMIN="${DEST_ADMIN_DATABASE_URL:-$(db_with_name "$URL" postgres)}"
    psql_url "$ADMIN" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"${DB}\" WITH (FORCE)"
  else
    log "staging database $DB kept (not dropped)"
  fi
  log "deleting dumps"
  rm -rf "$PILOT_DIR/dumps"
else
  log "removing images eos-frontend:*"
  docker images --format '{{.Repository}}:{{.Tag}}' | grep '^eos-frontend:' | xargs -r docker rmi -f || true
fi

if (( REMOVE_SETTINGS == 1 )); then
  log "removing $PILOT_DIR (settings, results)"
  rm -rf "${PILOT_DIR:?}"
else
  log "kept $PILOT_DIR/results for the write-up; remove the rest with --remove-settings when finished"
fi
log "cleanup done"
