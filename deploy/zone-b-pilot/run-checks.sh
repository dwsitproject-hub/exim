#!/usr/bin/env bash
# Pilot checks. Output is also saved to /opt/eos-pilot/results/ for the write-up to the HA lead.
#
#   ./run-checks.sh app        # on the BE server: ha-check inside the app image (9 checks)
#   ./run-checks.sh failover   # on the BE server: 80 requests through the FE while one backend is stopped
#   ./run-checks.sh dbdrop     # on the BE server: kill the app's DB sessions, next request must still work
#   ./run-checks.sh mail       # on the BE server: show what Mailpit caught (each e-mail exactly once)
#   ./run-checks.sh all        # app, failover, dbdrop, mail
#
# Tests through the ALB (guideline phase 8; need PILOT_ALB_URL, see the section below):
#   ./run-checks.sh loop [60]            # request loop, you stop/start things by hand (T2-T5, T9 with PILOT_USER/PASS)
#   ./run-checks.sh outage fe|be [30] [allow]  # stops this server's container for you while the loop runs (T2, T3, T4, T5)
#   ./run-checks.sh spread               # 40 requests through the ALB, optionally 10 via the Zone B address
#   ./run-checks.sh closed               # T10: backends and the internal listener must not answer from an office laptop
#   ./run-checks.sh files | files-verify <name>   # T7: a file written on one backend is visible on the other
#   ./run-checks.sh prod before|after    # T11: nothing outside the pilot changed on this server
#   app with HA_NODE1/HA_NODE2 set       # T1: cross-zone sign-in/session checks
#
# failover and dbdrop need a tester sign-in and the frontend URL:
#   PILOT_FE_URL=http://172.28.96.50:8082 PILOT_USER=tester@energi-up.com PILOT_PASS='...' ./run-checks.sh failover

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WHAT="${1:-all}"
mkdir -p "$PILOT_DIR/results" 2>/dev/null || { PILOT_DIR="$PWD/eos-pilot-local"; mkdir -p "$PILOT_DIR/results"; }   # e.g. an office laptop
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
  # Cross-zone checks (guideline T1) run when both backends' base URLs are given:
  #   HA_NODE1=http://172.28.96.51:13001 HA_NODE2=http://172.28.85.51:13001 PILOT_USER=... PILOT_PASS=... ./run-checks.sh app
  local -a extra=()
  if [[ -n "${HA_NODE1:-}" && -n "${HA_NODE2:-}" ]]; then
    extra+=(-e "HA_NODE1=$HA_NODE1" -e "HA_NODE2=$HA_NODE2" -e "HA_USER=${PILOT_USER:-}" -e "HA_PASS=${PILOT_PASS:-}")
    log "cross-node checks on: $HA_NODE1 and $HA_NODE2"
  else
    warn "HA_NODE1 / HA_NODE2 not set: only single-node checks run (set both for the cross-zone proof)"
  fi
  if dc be run --rm --no-deps "${extra[@]}" --entrypoint npm backend run ha-check:prod; then verdict ok "ha-check passed"; else verdict bad "ha-check failed"; fi
}

# ---------------------------------------------------------------------------------------------------------
# Tests through the ALB (guideline phase 8). They need only curl, so most run from an office laptop (git bash,
# WSL) or from any server in the VPC.
#   PILOT_ALB_URL   what users open, e.g. http://eos-pilot.kpndomain.com  (hosts-file line) or the ALB address
#   PILOT_ALB_HOST  Host header to send when PILOT_ALB_URL is an address, e.g. eos-pilot.kpndomain.com
#   PILOT_USER/PASS optional: the loop then calls /auth/me with a real sign-in (test T9, users stay signed in)
# ---------------------------------------------------------------------------------------------------------
alb_curl() { # alb_curl PATH [curl args] -> prints the HTTP code, 000 on failure
  local path="$1"; shift
  local -a h=()
  [[ -n "${PILOT_ALB_HOST:-}" ]] && h=(-H "Host: $PILOT_ALB_HOST")
  curl -s -m 5 -o /dev/null -w '%{http_code}' "${h[@]}" "$@" "${PILOT_ALB_URL%/}$path" 2>/dev/null || true
}
alb_login() { # sign in through the ALB; sets ALB_TOKEN
  local body code
  body="$(printf '{"email":"%s","password":"%s"}' "$PILOT_USER" "$PILOT_PASS")"
  local -a h=(); [[ -n "${PILOT_ALB_HOST:-}" ]] && h=(-H "Host: $PILOT_ALB_HOST")
  code="$(curl -s -m 20 -c "$JAR" -o /dev/null -w '%{http_code}' -X POST "${h[@]}" "${PILOT_ALB_URL%/}/api/backend/auth/login" -H 'Content-Type: application/json' -d "$body")"
  [[ "$code" == "200" || "$code" == "201" ]] || die "sign-in through the ALB failed (HTTP $code)"
  ALB_TOKEN="$(awk '$6=="eos_access" {print $7}' "$JAR")"
  [[ -n "$ALB_TOKEN" ]] || die "no access cookie after sign-in"
}
alb_probe() { # one request; prints the HTTP code
  if [[ -n "${ALB_TOKEN:-}" ]]; then alb_curl /api/backend/auth/me -H "Authorization: Bearer $ALB_TOKEN"; else alb_curl /api/backend/health; fi
}
need_alb() { [[ -n "${PILOT_ALB_URL:-}" ]] || die "set PILOT_ALB_URL (and PILOT_ALB_HOST when it is an address)"; }

# loop SECONDS [LOGFILE]: one request every 0.2 s; prints a count per status code and leaves the series in LOGFILE
run_loop() {
  local secs="$1" series="${2:-$(mktemp)}" end c
  end=$((SECONDS + secs))
  : >"$series"
  while (( SECONDS < end )); do
    c="$(alb_probe)"; [[ "$c" == "000" ]] && c="ERR"
    printf '%s %s\n' "$(date +%s)" "$c" >>"$series"
    sleep 0.2
  done
}
summarize_series() { awk '{print $2}' "$1" | sort | uniq -c | awk '{printf "        %s x %s\n", $1, $2}'; }
failed_in() { awk '$2!="200"' "$1" | wc -l | tr -d ' '; }
tail_ok() { tail -n "${2:-10}" "$1" | awk '$2!="200"' | wc -l | tr -d ' '; }  # failures in the last N requests

check_loop() {
  need_alb
  local secs="${1:-60}" series; series="$(mktemp)"
  [[ -n "${PILOT_USER:-}" && -n "${PILOT_PASS:-}" ]] && alb_login
  log "== request loop through $PILOT_ALB_URL for ${secs}s${ALB_TOKEN:+ (signed in: /auth/me)}; do the outage by hand meanwhile"
  run_loop "$secs" "$series"
  summarize_series "$series"
  if [[ "$(failed_in "$series")" == "0" ]]; then verdict ok "loop: every request returned 200"; else verdict bad "loop: $(failed_in "$series") request(s) failed"; fi
  rm -f "$series"
}

# outage fe|be [DOWN_SECONDS=30] [ALLOW_FAIL=0]: on THIS server, stop its container, wait, start it again, while a
# request loop runs through the ALB. Pass = at most ALLOW_FAIL failed requests and the last 10 all 200 (recovered).
#   T2 one frontend down : ./run-checks.sh outage fe        (on a frontend server)
#   T3 one backend down  : ./run-checks.sh outage be        (on a backend server)
#   T4 every backend down: run `outage be 30 1000` on BOTH backend servers at the same time; 502 while down is expected
#   T5 zone outage       : run `outage fe 30 40` on FE Zone B and `outage be 30 40` on BE Zone B at the same time
check_outage() {
  need_alb
  local role="${1:-}" down="${2:-30}" allow="${3:-0}" svc series victim
  case "$role" in fe) svc=frontend ;; be) svc=backend ;; *) die "usage: outage fe|be [down_seconds] [allow_fail]" ;; esac
  victim="$(docker ps --filter "label=com.docker.compose.project=eos-pilot-$role" --filter "label=com.docker.compose.service=$svc" --format '{{.Names}}' | head -n 1)"
  [[ -n "$victim" ]] || die "no running '$svc' container of the pilot on this server"
  [[ -n "${PILOT_USER:-}" && -n "${PILOT_PASS:-}" ]] && alb_login
  series="$(mktemp)"
  local total=$((10 + down + 25)) rec_start rec_end
  log "== outage: stop $victim for ${down}s while ${total}s of requests go through $PILOT_ALB_URL (allowed failures: $allow)"
  run_loop "$total" "$series" &
  local lp=$!
  sleep 10
  log "stopping $victim"; docker stop "$victim" >/dev/null
  sleep "$down"
  log "starting $victim"; rec_start="$(date +%s)"; docker start "$victim" >/dev/null
  wait "$lp"
  summarize_series "$series"
  rec_end="$(awk -v s="$rec_start" '$1>=s && $2=="200" {print $1; exit}' "$series")"
  [[ -n "$rec_end" ]] && log "first 200 after the start: $((rec_end - rec_start)) s" || warn "no 200 after the start"
  local f t; f="$(failed_in "$series")"; t="$(tail_ok "$series" 10)"
  if (( f <= allow && t == 0 )); then verdict ok "outage $role: $f failed request(s) (allowed $allow), recovered"; else verdict bad "outage $role: $f failed request(s) (allowed $allow), $t failure(s) in the last 10 requests"; fi
  rm -f "$series"
}

# closed (T10): from an office laptop. Nothing a user can reach may answer on a backend port or on the ALB internal listener.
#   PILOT_CLOSED_TARGETS="172.28.96.51:13001 172.28.85.51:13001 172.28.92.68:13000 172.28.103.207:13000"
check_closed() {
  [[ -n "${PILOT_CLOSED_TARGETS:-}" ]] || die "set PILOT_CLOSED_TARGETS to the backend addresses and the ALB internal listener (host:port, space separated)"
  log "== backends closed to users (run this from an office laptop, NOT from a frontend server)"
  local t code
  for t in $PILOT_CLOSED_TARGETS; do
    code="$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$t/api/v1/health/ready" 2>/dev/null || true)"
    if [[ "$code" == "000" || -z "$code" ]]; then verdict ok "$t is not reachable from here"; else verdict bad "$t answered HTTP $code: users can reach it"; fi
  done
}

# spread: 40 requests through the ALB (and 10 through the Zone B address) must all be 200.
check_spread() {
  need_alb
  log "== 40 requests through $PILOT_ALB_URL"
  local i ok=0 c
  # EOS's home page redirects to /login (307) for a signed-out visitor: that is a frontend answering, so it counts.
  for i in $(seq 1 40); do c="$(alb_curl "/?albtest=$i")"; [[ "$c" =~ ^(200|307|308)$ ]] && ok=$((ok + 1)); done
  if (( ok == 40 )); then verdict ok "ALB: 40 of 40 answered by a frontend"; else verdict bad "ALB: $ok of 40 answered by a frontend"; fi
  if [[ -n "${PILOT_ALB_ZONEB_URL:-}" ]]; then
    local save="$PILOT_ALB_URL"; PILOT_ALB_URL="$PILOT_ALB_ZONEB_URL"; ok=0
    for i in $(seq 1 10); do c="$(alb_curl "/api/backend/health")"; [[ "$c" == "200" ]] && ok=$((ok + 1)); done
    PILOT_ALB_URL="$save"
    if (( ok == 10 )); then verdict ok "ALB Zone B address: 10 of 10 answered 200"; else verdict bad "ALB Zone B address: $ok of 10 answered 200"; fi
  fi
  log "each frontend must have served some of them: docker logs eos-pilot-fe-frontend-1 2>&1 | grep -c albtest   (on both frontends; the counts add up to 40 if the app logs requests)"
}

# files (T7): on a backend server, write a marker into the shared files folder; then verify it on the other zone.
#   ./run-checks.sh files                 -> prints the name; on the OTHER backend: ./run-checks.sh files-verify <name>
#   PILOT_PEER_SSH=user@172.28.85.51 ./run-checks.sh files   -> does both steps over ssh
check_files() {
  local dir name; dir="$(env_get "$PILOT_DIR/compose.env" STORAGE_HOST_MOUNT)"
  [[ -n "$dir" && -d "$dir" ]] || die "STORAGE_HOST_MOUNT ('$dir') is not a folder on this server"
  name=".ha-files-check-$(hostname)-$(date +%s)"
  echo "written by $(hostname) at $(date -Is)" >"$dir/$name" || die "cannot write into $dir"
  log "wrote $dir/$name"
  if [[ -n "${PILOT_PEER_SSH:-}" ]]; then
    if ssh -o BatchMode=yes -o ConnectTimeout=10 "$PILOT_PEER_SSH" "test -f '$dir/$name' && rm -f '$dir/$name'"; then
      rm -f "$dir/$name"; verdict ok "files: a file written here is visible on $PILOT_PEER_SSH (and was removed)"
    else rm -f "$dir/$name"; verdict bad "files: $PILOT_PEER_SSH does not see $dir/$name; the Synology folder is not shared"; fi
  else
    log "now run on the OTHER backend server:  ./run-checks.sh files-verify $name"
    log "(then upload a file in the app and list it on both servers: ls -lt $dir | head -5)"
  fi
}
check_files_verify() {
  local name="${1:-}" dir; dir="$(env_get "$PILOT_DIR/compose.env" STORAGE_HOST_MOUNT)"
  [[ -n "$name" ]] || die "usage: files-verify <name printed by 'files'>"
  if [[ -f "$dir/$name" ]]; then rm -f "$dir/$name"; verdict ok "files: $name written on the other zone is visible here (removed)"; else verdict bad "files: $dir/$name not found: the two backends do not share the folder"; fi
}

# prod before|after (T11): nothing on this server changed except the pilot. Run `prod before` first, `prod after` last.
check_prod() {
  local when="${1:-}" f snap
  [[ "$when" == "before" || "$when" == "after" ]] || die "usage: prod before|after"
  f="$PILOT_DIR/results/prod-$when.txt"
  snap="$(
    echo "## containers that are not the pilot"; docker ps -a --format '{{.Names}} {{.Image}} {{.Status}}' | grep -v '^eos-pilot-' | sed -E 's/(Up|Exited|Created) .*/\1/' | sort
    echo "## listening ports"; (ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null) | awk 'NR>1 {print $4}' | sort -u
    echo "## cron"; crontab -l 2>/dev/null | grep -vE '^\s*(#|$)' | sort
    echo "## fstab"; grep -vE '^\s*(#|$)' /etc/fstab 2>/dev/null | sort
  )"
  printf '%s\n' "$snap" >"$f"; log "saved $f"
  if [[ "$when" == "after" ]]; then
    if [[ ! -f "$PILOT_DIR/results/prod-before.txt" ]]; then die "run 'prod before' first"; fi
    if diff -u "$PILOT_DIR/results/prod-before.txt" "$f"; then verdict ok "nothing outside the pilot changed on this server"; else verdict bad "this server changed outside the pilot (see the diff above)"; fi
  fi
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
  loop) check_loop "${2:-60}" ;;
  outage) check_outage "${2:-}" "${3:-30}" "${4:-0}" ;;
  closed) check_closed ;;
  spread) check_spread ;;
  files) check_files ;;
  files-verify) check_files_verify "${2:-}" ;;
  prod) check_prod "${2:-}" ;;
  all) check_app; check_failover; check_dbdrop; check_mail ;;
  *) die "unknown check '$WHAT'" ;;
esac

echo
if (( RESULT_FAILS > 0 )); then printf '%s%d check(s) failed%s\n' "$C_BAD" "$RESULT_FAILS" "$C_OFF"; exit 1; fi
printf '%sDone, no failures%s. Results: %s\n' "$C_OK" "$C_OFF" "$OUT"
