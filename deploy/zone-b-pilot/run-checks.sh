#!/usr/bin/env bash
# Pilot checks. Output is also saved to /opt/eos-pilot/results/ for the write-up to the HA lead.
#
#   ./run-checks.sh app        # on the BE server: ha-check inside the app image (9 checks)
#   ./run-checks.sh failover   # on the BE server: 80 requests through the FE while one backend is stopped
#   ./run-checks.sh dbdrop     # on the BE server: kill the app's DB sessions, next request must still work
#   ./run-checks.sh mail       # on the BE server: show what Mailpit caught (each e-mail exactly once)
#   ./run-checks.sh all        # app, failover, dbdrop, mail
#
# failover and dbdrop need a tester sign-in and the frontend URL:
#   PILOT_FE_URL=http://172.28.96.50:8082 PILOT_USER=tester@energi-up.com PILOT_PASS='...' ./run-checks.sh failover

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WHAT="${1:-all}"
mkdir -p "$PILOT_DIR/results"
OUT="$PILOT_DIR/results/checks-$(date +%Y%m%d-%H%M%S).txt"
exec > >(tee -a "$OUT") 2>&1
log "saving output to $OUT"

FE="${PILOT_FE_URL:-}"
JAR="$(mktemp)"; trap 'rm -f "$JAR"' EXIT
RESULT_FAILS=0
verdict() { if [[ "$1" == "ok" ]]; then printf '%sPASS%s  %s\n' "$C_OK" "$C_OFF" "$2"; else printf '%sFAIL%s  %s\n' "$C_BAD" "$C_OFF" "$2"; RESULT_FAILS=$((RESULT_FAILS + 1)); fi; }

fe_login() {
  [[ -n "$FE" && -n "${PILOT_USER:-}" && -n "${PILOT_PASS:-}" ]] || die "set PILOT_FE_URL, PILOT_USER and PILOT_PASS"
  local body code
  body="$(printf '{"email":"%s","password":"%s"}' "$PILOT_USER" "$PILOT_PASS")"
  code="$(curl -s -m 20 -c "$JAR" -o /dev/null -w '%{http_code}' -X POST "$FE/api/backend/auth/login" -H 'Content-Type: application/json' -d "$body")"
  [[ "$code" == "200" || "$code" == "201" ]] || die "sign-in through the frontend failed (HTTP $code)"
  TOKEN="$(awk '$6=="eos_access" {print $7}' "$JAR")"
  [[ -n "$TOKEN" ]] || die "no access cookie after sign-in"
}
fe_me() { curl -s -m 20 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" "$FE/api/backend/auth/me"; }

check_app() {
  log "== app checks inside the image (ha-check)"
  export EOS_IMAGE_TAG="${EOS_IMAGE_TAG:-current}"
  if dc be run --rm --no-deps --entrypoint npm backend run ha-check:prod; then verdict ok "ha-check passed"; else verdict bad "ha-check failed"; fi
}

check_failover() {
  log "== failover: 80 requests through the frontend, one backend container stopped at request 30"
  fe_login
  local victim ok=0 bad="" i c stop_pid=""
  victim="$(docker ps --filter "label=com.docker.compose.project=eos-pilot-be" --filter "label=com.docker.compose.service=backend" --format '{{.Names}}' | head -n 1)"
  [[ -n "$victim" ]] || die "no running 'backend' container found (is PILOT_TWO=true and release.sh be done?)"
  for i in $(seq 1 80); do
    if (( i == 30 )); then log "stopping $victim"; docker stop "$victim" >/dev/null & stop_pid=$!; fi
    c="$(fe_me)"
    if [[ "$c" == "200" ]]; then ok=$((ok + 1)); else bad="$bad $i:$c"; fi
    sleep 0.1
  done
  if [[ -n "$stop_pid" ]]; then wait "$stop_pid" || true; fi
  log "restarting $victim"; docker start "$victim" >/dev/null
  if (( ok == 80 )); then verdict ok "failover: $ok/80 requests succeeded"; else verdict bad "failover: $ok/80 succeeded; failures:$bad"; fi
}

check_dbdrop() {
  log "== DB drop: kill the app's database sessions, the next request must still work"
  fe_login
  local before url db after
  before="$(fe_me)"
  url="$(env_get "$PILOT_DIR/backend.env" DATABASE_URL)"; db="$(db_name "$url")"
  psql_url "$url" -Atc "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname='${db}' AND usename=current_user AND pid<>pg_backend_pid()" | sed 's/^/        sessions killed: /'
  sleep 1
  after="$(fe_me)"
  if [[ "$before" == "200" && "$after" == "200" ]]; then verdict ok "request after the DB drop: HTTP $after"; else verdict bad "before=$before after=$after"; fi
}

check_mail() {
  local mp; mp="$(env_get "$PILOT_DIR/compose.env" MAILPIT_UI_PORT)"; MAILPIT_UI_PORT="${mp:-${MAILPIT_UI_PORT:-8025}}"
  log "== mail: what Mailpit caught (open http://127.0.0.1:${MAILPIT_UI_PORT:-8025} through an SSH tunnel to read them)"
  local msgs
  if msgs="$(curl -fsS -m 5 "http://127.0.0.1:${MAILPIT_UI_PORT}/api/v1/messages")"; then
    printf '%s' "$msgs" | grep -oE '"(Subject|Snippet)":"[^"]{0,80}' | head -20 || true
    log "Mailpit is up. Each e-mail your tests triggered must appear exactly once; no mail reached a real inbox."
  else
    warn "Mailpit not reachable on this host"
  fi
}

case "$WHAT" in
  app) check_app ;;
  failover) check_failover ;;
  dbdrop) check_dbdrop ;;
  mail) check_mail ;;
  all) check_app; check_failover; check_dbdrop; check_mail ;;
  *) die "unknown check '$WHAT'" ;;
esac

echo
if (( RESULT_FAILS > 0 )); then printf '%s%d check(s) failed%s\n' "$C_BAD" "$RESULT_FAILS" "$C_OFF"; exit 1; fi
printf '%sDone, no failures%s. Results: %s\n' "$C_OK" "$C_OFF" "$OUT"
