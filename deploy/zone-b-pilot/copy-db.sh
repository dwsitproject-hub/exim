#!/usr/bin/env bash
# Copy the production database into the pilot database (eos_pilot*), on the staging RDS.
#
#   SRC_DATABASE_URL='postgres://readonly:...@<prod-rds>:5432/<prod-db>?sslmode=require' ./copy-db.sh [--recreate]
#
# Run on the backend server after preflight.sh be. Needs: DATABASE_URL (pilot) in /opt/eos-pilot/backend.env, and
# an account that may CREATE DATABASE (DEST_ADMIN_DATABASE_URL, default: the pilot URL with database 'postgres').
#
# Safety: reads production only (pg_dump); refuses to write anywhere but a database named eos_pilot*; refuses if
# source and target are the same database; dumps are chmod 600 and deleted afterwards (KEEP_DUMP=1 keeps them).
# After restoring it clears the copied login sessions (refresh_tokens).

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RECREATE=0; [[ "${1:-}" == "--recreate" ]] && RECREATE=1
have docker || die "docker is required (the postgres client runs in a container)"

SRC="${SRC_DATABASE_URL:-}"; [[ -n "$SRC" ]] || die "set SRC_DATABASE_URL (the production database, read-only account)"
DEST="$(env_get "$PILOT_DIR/backend.env" DATABASE_URL)"; [[ -n "$DEST" ]] || die "DATABASE_URL missing in $PILOT_DIR/backend.env"
DEST_DB="$(db_name "$DEST")"; SRC_DB="$(db_name "$SRC")"
[[ "$DEST_DB" == eos_pilot* ]] || die "target database is '$DEST_DB'; it must be named eos_pilot*"
read -r SH SP <<<"$(db_hostport "$SRC")"; read -r DH DP <<<"$(db_hostport "$DEST")"
[[ "$SH:$SP/$SRC_DB" != "$DH:$DP/$DEST_DB" ]] || die "source and target are the same database"
[[ "$SRC_DB" != eos_pilot* ]] || die "source '$SRC_DB' looks like a pilot database; the source must be the production database"
ADMIN="${DEST_ADMIN_DATABASE_URL:-$(db_with_name "$DEST" postgres)}"

log "source:  $SH:$SP/$SRC_DB (read-only dump)"
log "target:  $DH:$DP/$DEST_DB (pilot)"

EXISTS="$(psql_url "$ADMIN" -Atc "SELECT 1 FROM pg_database WHERE datname='${DEST_DB}'" | tr -d '[:space:]')"
if [[ "$EXISTS" == "1" ]]; then
  (( RECREATE == 1 )) || die "database $DEST_DB already exists; re-run with --recreate to drop and refill it"
  log "dropping existing $DEST_DB"
  psql_url "$ADMIN" -v ON_ERROR_STOP=1 -c "DROP DATABASE \"${DEST_DB}\" WITH (FORCE)"
fi
log "creating empty $DEST_DB"
psql_url "$ADMIN" -v ON_ERROR_STOP=1 -c "CREATE DATABASE \"${DEST_DB}\""

mkdir -p "$PILOT_DIR/dumps"; chmod 700 "$PILOT_DIR/dumps"
DUMP="$PILOT_DIR/dumps/prod-$(date +%Y%m%d-%H%M%S).sql.gz"
umask 077
log "dumping production -> $DUMP"
pg_dump_url "$SRC" --no-owner --no-acl --format=plain | gzip > "$DUMP"
[[ -s "$DUMP" ]] || die "dump is empty"
log "dump size: $(du -h "$DUMP" | cut -f1)"

log "restoring into $DEST_DB (stops on the first real error)"
gunzip -c "$DUMP" | psql_url "$DEST" -v ON_ERROR_STOP=1 -q -o /dev/null

log "clearing copied login sessions"
psql_url "$DEST" -v ON_ERROR_STOP=1 -c "TRUNCATE refresh_tokens"

log "row counts (sanity):"
psql_url "$DEST" -At -c "SELECT 'users', count(*) FROM users UNION ALL SELECT 'shipments', count(*) FROM shipments" | sed 's/^/        /'

if [[ "${KEEP_DUMP:-0}" == "1" ]]; then warn "dump kept at $DUMP (delete it when done)"; else rm -f "$DUMP"; log "dump deleted"; fi
log "done. Next: ./release.sh be   (runs migrations once, then starts the backends)"
