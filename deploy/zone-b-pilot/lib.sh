#!/usr/bin/env bash
# Shared helpers for the EOS Zone B pilot scripts. Source this file; do not run it.
#
# Layout on each Zone B server (settings are OUTSIDE the code checkout, never in Git):
#   /opt/exim            code checkout (branch feat/ha-zone-b)
#   /opt/eos-pilot/     compose.env, backend.env, frontend.env, certs/, dumps/, results/
#
# Override with EOS_PILOT_DIR / EOS_REPO_DIR.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="${EOS_REPO_DIR:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
PILOT_DIR="${EOS_PILOT_DIR:-/opt/eos-pilot}"
PG_CLIENT_TAG="${PG_CLIENT_TAG:-16-alpine}"

# shellcheck disable=SC2034  # colours are used by the scripts that source this file
if [[ -t 1 ]]; then C_OK=$'\033[32m'; C_BAD=$'\033[31m'; C_WARN=$'\033[33m'; C_OFF=$'\033[0m'; else C_OK=""; C_BAD=""; C_WARN=""; C_OFF=""; fi

log()  { printf '[pilot] %s\n' "$*"; }
warn() { printf '%s[pilot] WARN: %s%s\n' "$C_WARN" "$*" "$C_OFF" >&2; }
die()  { printf '%s[pilot] ERROR: %s%s\n' "$C_BAD" "$*" "$C_OFF" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# env_get FILE KEY -> last uncommented KEY=value in FILE, quotes stripped, empty if absent.
env_get() {
  local file="$1" key="$2" line
  [[ -f "$file" ]] || { printf ''; return 0; }
  line="$(grep -E "^[[:space:]]*${key}=" "$file" | tail -n 1 || true)"
  line="${line#*=}"
  line="${line%$'\r'}"
  line="${line%\"}"; line="${line#\"}"
  line="${line%\'}"; line="${line#\'}"
  printf '%s' "$line"
}

# role_ok be|fe
role_ok() { [[ "${1:-}" == "be" || "${1:-}" == "fe" ]] || die "role must be 'be' or 'fe'"; }

compose_file() {
  case "$1" in
    be) printf '%s/docker-compose.ha.backend.yml' "$REPO_DIR" ;;
    fe) printf '%s/docker-compose.ha.frontend.yml' "$REPO_DIR" ;;
  esac
}

# dc ROLE args...  -> docker compose for that role, with the pilot settings and a project name per role
# (the frontend and backend files both define a network called "eos", so they must be separate projects).
dc() {
  local role="$1"; shift
  role_ok "$role"
  local files=(-f "$(compose_file "$role")")
  if [[ "$role" == "be" ]]; then
    files+=(-f "$SCRIPT_DIR/docker-compose.pilot.backend.yml" --profile pilot-two)
  fi
  docker compose -p "eos-pilot-$role" "${files[@]}" --env-file "$PILOT_DIR/compose.env" "$@"
}

# bind_host -> address this server answers on for itself (BIND_ADDR, else loopback)
bind_host() { local b; b="$(env_get "$PILOT_DIR/compose.env" BIND_ADDR)"; if [[ -z "$b" || "$b" == "0.0.0.0" ]]; then printf 127.0.0.1; else printf '%s' "$b"; fi; }

# db_name URL -> database name (no query string)
db_name() { local u="${1##*/}"; printf '%s' "${u%%\?*}"; }
# db_hostport URL -> host and port, space separated
db_hostport() {
  local rest="${1#*://}"; rest="${rest#*@}"; rest="${rest%%/*}"
  local host="${rest%%:*}" port="5432"
  [[ "$rest" == *:* ]] && port="${rest##*:}"
  printf '%s %s' "$host" "$port"
}
# db_with_name URL NAME -> same URL, other database name (keeps ?query)
db_with_name() {
  local url="$1" name="$2" q=""
  [[ "$url" == *\?* ]] && q="?${url#*\?}"
  printf '%s/%s%s' "${url%/*}" "$name" "$q"
}

# pg_client ENVVAR_URL args... : run a postgres client tool in a throwaway container. The URL travels in the
# environment (never on a command line), and the host network is used so private RDS names resolve.
psql_url() { # psql_url URL [psql args...]
  local url="$1"; shift
  docker run --rm -i -e PGURL="$url" -e PGCONNECT_TIMEOUT=15 --entrypoint sh "postgres:${PG_CLIENT_TAG}" -c 'exec psql "$PGURL" "$@"' sh "$@"
}
pg_dump_url() { # pg_dump_url URL [args...]
  local url="$1"; shift
  docker run --rm -e PGURL="$url" --entrypoint sh "postgres:${PG_CLIENT_TAG}" -c 'exec pg_dump "$PGURL" "$@"' sh "$@"
}

# wait_http URL SECONDS [curl args...] -> 0 once the URL answers 2xx
wait_http() {
  local url="$1" secs="$2"; shift 2
  local end=$((SECONDS + secs))
  while (( SECONDS < end )); do
    if curl -fsS -m 3 -o /dev/null "$@" "$url" 2>/dev/null; then return 0; fi
    sleep 2
  done
  return 1
}
