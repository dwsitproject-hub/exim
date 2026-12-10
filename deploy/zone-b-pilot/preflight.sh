#!/usr/bin/env bash
# Pre-flight check for the EOS Zone B pilot. Run BEFORE the first release and before every re-release.
#
#   ./preflight.sh be     # on the backend server  (172.28.96.51 in the plan)
#   ./preflight.sh fe     # on the frontend server (172.28.96.50 in the plan)
#
# Fails (exit 1) on: unfilled settings, anything that could touch production (database, integrations, SSO,
# mail, shared files), taken ports, a Docker subnet that clashes with a route, no Internet or DB access, a
# missing NAS marker, and leftovers cloned from Zone A. Warnings do not fail the run.

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

set +e   # each check records its own result; one failing check must not stop the others

ROLE="${1:-}"; role_ok "$ROLE"
FAILS=0; WARNS=0
pass() { printf '%sPASS%s  %s\n' "$C_OK" "$C_OFF" "$*"; }
fail() { printf '%sFAIL%s  %s\n' "$C_BAD" "$C_OFF" "$*"; FAILS=$((FAILS + 1)); }
note() { printf '%sWARN%s  %s\n' "$C_WARN" "$C_OFF" "$*"; WARNS=$((WARNS + 1)); }

COMPOSE_ENV="$PILOT_DIR/compose.env"
BACKEND_ENV="$PILOT_DIR/backend.env"
FRONTEND_ENV="$PILOT_DIR/frontend.env"

ip_to_int() { local IFS=.; read -r a b c d <<<"$1"; printf '%s' $(( (a << 24) + (b << 16) + (c << 8) + d )); }
# cidr_range CIDR -> "start end" as integers (bare address = /32)
cidr_range() {
  local ip="${1%%/*}" len=32
  [[ "$1" == */* ]] && len="${1##*/}"
  local s; s="$(ip_to_int "$ip")"
  local size=$(( 1 << (32 - len) ))
  s=$(( s & ~(size - 1) & 0xFFFFFFFF ))
  printf '%s %s' "$s" $(( s + size - 1 ))
}
overlaps() { # overlaps CIDR_A CIDR_B
  local a b
  read -r a1 a2 <<<"$(cidr_range "$1")"; read -r b1 b2 <<<"$(cidr_range "$2")"
  (( a1 <= b2 && b1 <= a2 ))
}

check_tools() {
  have docker || { fail "docker is not installed"; return; }
  docker compose version >/dev/null 2>&1 && pass "docker compose available" || fail "docker compose plugin missing"
  have git && pass "git available" || fail "git missing"
  have curl && pass "curl available" || fail "curl missing"
}

check_settings_files() {
  [[ -f "$COMPOSE_ENV" ]] && pass "$COMPOSE_ENV exists" || { fail "$COMPOSE_ENV missing (copy examples/compose.env.example)"; return; }
  local f
  if [[ "$ROLE" == "be" ]]; then f="$BACKEND_ENV"; else f="$FRONTEND_ENV"; fi
  [[ -f "$f" ]] && pass "$f exists" || { fail "$f missing (copy the matching example)"; return; }
  # Unfilled placeholders: <...> or CHANGE_ME on an uncommented line.
  local bad
  bad="$(grep -nE '^[[:space:]]*[A-Z_]+=.*(<[^>]+>|CHANGE_ME)' "$COMPOSE_ENV" "$f" || true)"
  [[ -z "$bad" ]] && pass "no unfilled placeholders" || { fail "unfilled settings:"; printf '%s\n' "$bad" | sed 's/=.*/=.../' | sed 's/^/        /'; }
  local perm; perm="$(stat -c '%a' "$f" 2>/dev/null || echo "")"
  if [[ -n "$perm" && "$perm" != "600" && "$perm" != "640" ]]; then note "$f permissions are $perm (use chmod 600)"; fi
}

check_isolation_be() {
  [[ -f "$BACKEND_ENV" ]] || return 0
  local url db flag
  url="$(env_get "$BACKEND_ENV" DATABASE_URL)"
  if [[ -z "$url" ]]; then fail "DATABASE_URL is empty"; else
    db="$(db_name "$url")"
    if [[ "$db" == eos_pilot* ]]; then pass "database is a pilot database ($db)"
    elif [[ "$db" == eos_staging* || ( -n "$(env_get "$COMPOSE_ENV" STAGING_DB_NAME)" && "$db" == "$(env_get "$COMPOSE_ENV" STAGING_DB_NAME)" ) ]]; then pass "database is the STAGING database ($db): shared with the staging app, never dropped by cleanup"
    else fail "DATABASE_URL points at '$db'; the pilot may only use eos_pilot* or the staging database eos_staging* (if the staging database has another name, set STAGING_DB_NAME=<that name> in compose.env; only for the staging RDS)"; fi
  fi
  for flag in PO_POLLING_ENABLED DHM_ENABLED COUPA_STAGING_INTEGRATION_ENABLED; do
    if [[ "$(env_get "$BACKEND_ENV" "$flag" | tr '[:upper:]' '[:lower:]')" == "true" ]]; then fail "$flag=true would call a real partner system; set it to false"; fi
  done
  local eta; eta="$(env_get "$BACKEND_ENV" ETA_REMINDER_ENABLED | tr '[:upper:]' '[:lower:]')"
  if [[ "$eta" == "false" ]]; then pass "ETA reminder explicitly off"
  elif [[ "$eta" == "true" && "$(env_get "$COMPOSE_ENV" PILOT_JOB_TEST)" == "eta" ]]; then note "ETA reminder is ON for the T7 job test (PILOT_JOB_TEST=eta); its mail goes to Mailpit only. Switch it off again after the test"
  else fail "set ETA_REMINDER_ENABLED=false (it defaults to true). For the T7 job test only, also set PILOT_JOB_TEST=eta in compose.env"; fi
  if [[ -z "$(env_get "$BACKEND_ENV" OIDC_DISCOVERY_URL)$(env_get "$BACKEND_ENV" OIDC_CLIENT_ID)$(env_get "$BACKEND_ENV" OIDC_REDIRECT_URI)" ]]; then pass "Hub SSO off (local sign-in only)"; else fail "OIDC_* must be empty in the pilot (the Hub only knows production redirect URLs)"; fi
  local smtp; smtp="$(env_get "$BACKEND_ENV" SMTP_HOST)"
  local smtp_port; smtp_port="$(env_get "$BACKEND_ENV" SMTP_PORT)"; smtp_port="${smtp_port:-1025}"
  if [[ "$smtp" == "mailpit" ]]; then
    pass "mail goes to the Mailpit on this server"
  elif [[ "$smtp" =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.) ]]; then
    # The other zone's backend uses the one shared catcher on the first backend server, by private address.
    if (exec 3<>"/dev/tcp/$smtp/$smtp_port") 2>/dev/null; then pass "mail goes to the shared Mailpit at $smtp:$smtp_port (reachable)"
    else fail "shared Mailpit $smtp:$smtp_port not reachable: start the first backend server, set MAILPIT_SMTP_BIND there, allow TCP $smtp_port from this server"; fi
  else
    fail "SMTP_HOST must be 'mailpit' or the private address of the shared Mailpit (is '${smtp:-unset}'); no real user may get a test e-mail"
  fi
  local sec; sec="$(env_get "$BACKEND_ENV" JWT_ACCESS_SECRET)"
  if (( ${#sec} >= 32 )); then pass "JWT secret set (${#sec} chars)"; else fail "JWT_ACCESS_SECRET must be at least 32 characters, generated for the pilot (never copied from production)"; fi
  local mount; mount="$(env_get "$COMPOSE_ENV" STORAGE_HOST_MOUNT)"
  if [[ "${mount,,}" == *pilot* ]]; then pass "files folder is a pilot folder ($mount)"; elif [[ "${ALLOW_SHARED_STORAGE:-0}" == "1" ]]; then note "STORAGE_HOST_MOUNT=$mount is not a pilot folder (ALLOW_SHARED_STORAGE=1)"; else fail "STORAGE_HOST_MOUNT ('${mount:-default}') must be its own pilot folder, never the production share"; fi
}

check_ports() {
  local ports=() p
  if [[ "$ROLE" == "be" ]]; then ports+=("$(env_get "$COMPOSE_ENV" BACKEND_PORT)")
    [[ "$(env_get "$COMPOSE_ENV" PILOT_TWO | tr '[:upper:]' '[:lower:]')" == "true" ]] && ports+=("$(env_get "$COMPOSE_ENV" BACKEND_PORT_2)"); else ports+=("$(env_get "$COMPOSE_ENV" FRONTEND_PORT)"); fi
  if [[ "$ROLE" == "be" && "$(env_get "$BACKEND_ENV" SMTP_HOST)" == "mailpit" ]]; then local mup; mup="$(env_get "$COMPOSE_ENV" MAILPIT_UI_PORT)"; ports+=("${mup:-8025}"); fi
  local listing=""
  if have ss; then listing="$(ss -ltn 2>/dev/null || true)"; elif have netstat; then listing="$(netstat -ltn 2>/dev/null || true)"; else note "neither ss nor netstat found; ports not checked"; return; fi
  for p in "${ports[@]}"; do
    [[ -z "$p" ]] && { fail "a port setting is empty in compose.env"; continue; }
    if grep -qE "[:.]${p}[[:space:]]" <<<"$listing"; then
      # Already ours (re-release)? Compose labels the container with its project name.
      local ours; ours="$(docker ps --filter "label=com.docker.compose.project=eos-pilot-$ROLE" --format '{{.Ports}}' 2>/dev/null || true)"
      if grep -q ":${p}->" <<<"$ours"; then pass "port $p in use by the pilot itself"; else fail "port $p is already taken by something else (check with: ss -ltnp)"; fi
    else pass "port $p is free"; fi
  done
}

check_subnet() {
  local var cidr
  if [[ "$ROLE" == "be" ]]; then var=EOS_SUBNET; else var=EOS_SUBNET_FE; fi
  cidr="$(env_get "$COMPOSE_ENV" "$var")"
  [[ -z "$cidr" ]] && { fail "$var is empty"; return; }
  if overlaps "$cidr" "172.16.0.0/12"; then fail "$var=$cidr overlaps 172.16.0.0/12 (VPC range); use e.g. 192.168.250.0/24"; return; fi
  if overlaps "$cidr" "10.0.0.0/8"; then note "$var=$cidr is inside 10.0.0.0/8; make sure no office range covers it"; fi
  if ! have ip; then note "'ip' not found; subnet not compared with the routing table"; return; fi
  local dst clash=0 own=""
  own="$(docker network inspect "eos-pilot-${ROLE}_eos" --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}' 2>/dev/null || true)"
  while read -r dst _; do
    [[ "$dst" == "default" || -z "$dst" || "$dst" == "$own" ]] && continue
    if overlaps "$cidr" "$dst"; then fail "$var=$cidr clashes with route $dst"; clash=1; fi
  done < <(ip -4 route show 2>/dev/null)
  (( clash == 0 )) && pass "$var=$cidr does not clash with any route"
}

check_network() {
  if curl -sS -m 10 -o /dev/null https://github.com 2>/dev/null || curl -sS -m 10 -o /dev/null https://github.com 2>/dev/null; then pass "Internet reachable (git pull, image builds)"; else fail "no Internet from this server (needs the NAT/SNAT entry for the Zone B vSwitch)"; fi
  if [[ "$ROLE" == "be" && -f "$BACKEND_ENV" ]]; then
    local url h p; url="$(env_get "$BACKEND_ENV" DATABASE_URL)"
    if [[ -n "$url" ]]; then
      read -r h p <<<"$(db_hostport "$url")"
      # PREFLIGHT_DB_ADDR=host:port when this shell reaches the database under another address than the containers do.
      if [[ -n "${PREFLIGHT_DB_ADDR:-}" ]]; then h="${PREFLIGHT_DB_ADDR%%:*}"; p="${PREFLIGHT_DB_ADDR##*:}"; fi
      if timeout 6 bash -c "exec 3<>/dev/tcp/$h/$p" 2>/dev/null; then pass "database $h:$p reachable"; else fail "cannot reach database $h:$p"; fi
    fi
  fi
  if [[ "$ROLE" == "fe" && -f "$FRONTEND_ENV" ]]; then
    local urls u; urls="$(env_get "$FRONTEND_ENV" BACKEND_INTERNAL_URLS)"; [[ -z "$urls" ]] && urls="$(env_get "$FRONTEND_ENV" BACKEND_INTERNAL_URL)"
    [[ -z "$urls" ]] && fail "BACKEND_INTERNAL_URLS (or BACKEND_INTERNAL_URL) is empty"
    local IFS=','
    for u in $urls; do
      u="${u// /}"; [[ -z "$u" ]] && continue
      if curl -sS -m 5 -o /dev/null "$u/api/v1/health/live" 2>/dev/null; then pass "backend $u answers"; else note "backend $u does not answer yet (fine before the first backend release)"; fi
    done
  fi
}

check_storage_be() {
  [[ "$ROLE" == "be" ]] || return 0
  local req; req="$(env_get "$COMPOSE_ENV" STORAGE_REQUIRE_MOUNT)"; req="${req:-true}"
  local marker=".eos-mount" m d
  m="$(env_get "$COMPOSE_ENV" STORAGE_HOST_MOUNT)"; d="$(env_get "$COMPOSE_ENV" DRAFT_HOST_MOUNT)"
  if [[ "$req" == "true" ]]; then
    [[ -f "$m/$marker" ]] && pass "marker $m/$marker present" || fail "missing $m/$marker (mount the NAS folder, then: touch $m/$marker)"
    [[ -f "$d/$marker" ]] && pass "marker $d/$marker present" || fail "missing $d/$marker (mount the drafts folder, then: touch $d/$marker)"
  else
    note "STORAGE_REQUIRE_MOUNT=false: files go to local disk (pilot without the Synology route). Shared-file behaviour is NOT proven."
  fi
  if [[ "$(env_get "$BACKEND_ENV" DATABASE_SSL | tr '[:upper:]' '[:lower:]')" == "true" || "$(env_get "$COMPOSE_ENV" DATABASE_SSL | tr '[:upper:]' '[:lower:]')" != "false" ]]; then
    local ca; ca="$(env_get "$COMPOSE_ENV" DB_CA_HOST_PATH)"; ca="${ca:-$PILOT_DIR/certs}"
    [[ -s "$ca/apsaradb-ca.pem" ]] && pass "database CA file present" || fail "missing $ca/apsaradb-ca.pem (ApsaraDB CA bundle) or set DATABASE_SSL=false for a local test"
  fi
}

check_clean_server() {
  have docker || return 0
  local bad
  bad="$(docker ps -a --format '{{.Names}}' 2>/dev/null | grep -E 'prod|eos-backend-prod|eos-frontend-prod' || true)"
  local shared; shared="$(env_get "$COMPOSE_ENV" SHARED_SERVER | tr '[:upper:]' '[:lower:]')"
  local sf=fail; [[ "$shared" == "true" ]] && sf=note
  [[ -z "$bad" ]] && pass "no production-named containers on this server" || $sf "production-named containers found$([[ $sf == note ]] && echo ' (SHARED_SERVER=true: other apps run here; the pilot never touches them)' || echo ' (cloned from Zone A?)'): $(echo "$bad" | tr '\n' ' ')"
  if have crontab; then
    local cr; cr="$(crontab -l 2>/dev/null | grep -vE '^\s*(#|$)' || true)"
    [[ -z "$cr" ]] && pass "no cron entries for this user" || $sf "crontab has entries (a clone of Zone A runs production jobs; SHARED_SERVER=true makes this a warning): $(echo "$cr" | head -3 | tr '\n' '|')"
  fi
  if have systemctl && systemctl is-active --quiet nginx 2>/dev/null; then note "host nginx is running; make sure it carries no production vhost"; fi
  local free_gb; free_gb="$(df -Pk /var/lib/docker 2>/dev/null | awk 'NR==2 {print int($4/1024/1024)}')"
  if [[ -n "$free_gb" ]]; then (( free_gb >= 5 )) && pass "${free_gb} GB free for Docker" || fail "only ${free_gb} GB free for Docker (need 5+)"; fi
}

# Office and site ranges from the guideline's Environment reference (a Docker network inside any of them hides
# the real network from this server: replies to the office go to the bridge instead of the gateway).
OFFICE_RANGES=(172.30.0.0/16 172.31.0.0/16 172.23.0.0/16 172.16.0.0/16 10.1.1.0/24 10.10.10.0/24 192.168.100.0/29 192.168.1.0/24)

check_host_network() {
  have ip || { note "'ip' not found; host routes and Docker networks not checked"; return; }
  local gw_note
  # Routes the guideline's runbook (phase 2, step 2) says to check on every server: the Synology (backends) and an
  # office laptop must leave through the vSwitch gateway on the real NIC, never through a Docker bridge.
  local target label out
  local -a targets=("${PREFLIGHT_OFFICE_IP:-172.30.61.190}|an office address")
  [[ "$ROLE" == "be" ]] && targets+=("${SYNOLOGY_IP:-172.30.1.94}|the Synology")
  for t in "${targets[@]}"; do
    target="${t%%|*}"; label="${t##*|}"
    out="$(ip route get "$target" 2>/dev/null | head -n 1)"
    if [[ -z "$out" ]]; then fail "no route to $label ($target)"
    elif grep -qE 'dev (br-|docker)' <<<"$out"; then fail "route to $label ($target) goes through a Docker bridge: $out. Remove the cloned Docker network, see the guideline phase 2 step 2"
    else gw_note="$(grep -oE 'via [0-9.]+ dev [a-z0-9]+' <<<"$out" | head -n 1)"; pass "route to $label ($target): ${gw_note:-direct}"; fi
  done
  # Docker networks inside the office ranges (cloned from Zone A) or other 172.16/12 networks.
  local net sub r bad_office=() bad_other=()
  while read -r net; do
    [[ -z "$net" || "$net" == eos-pilot-* ]] && continue
    for sub in $(docker network inspect "$net" --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2>/dev/null); do
      [[ "$sub" == *:* ]] && continue
      local hit=0
      for r in "${OFFICE_RANGES[@]}"; do if overlaps "$sub" "$r"; then bad_office+=("$net=$sub"); hit=1; break; fi; done
      (( hit == 0 )) && overlaps "$sub" "172.16.0.0/12" && [[ "$net" != "bridge" ]] && bad_other+=("$net=$sub")
    done
  done < <(docker network ls --format '{{.Name}}' 2>/dev/null)
  if (( ${#bad_office[@]} > 0 )); then
    if [[ "$ROLE" == "fe" && "$(env_get "$COMPOSE_ENV" SHARED_SERVER | tr '[:upper:]' '[:lower:]')" == "true" ]]; then
      note "Docker networks of other apps inside the office/site ranges (SHARED_SERVER=true; the frontend does not call office addresses, so the pilot is not affected): ${bad_office[*]}"
    else fail "Docker networks inside the office/site ranges (hide the office; remove once the app is stopped): ${bad_office[*]}"; fi
  else pass "no Docker network inside the office ranges"; fi
  (( ${#bad_other[@]} > 0 )) && note "Docker networks inside 172.16.0.0/12 (VPC range): ${bad_other[*]}"
  # BIND_ADDR must be this server's own address.
  local bind; bind="$(env_get "$COMPOSE_ENV" BIND_ADDR)"
  if [[ -z "$bind" || "$bind" == "0.0.0.0" ]]; then
    note "BIND_ADDR is not set: ports are published on every interface. Set it to this server's private IP"
  elif [[ "$bind" == "127.0.0.1" ]]; then note "BIND_ADDR=127.0.0.1: reachable from this server only (fine for a local test, not behind the ALB)"
  elif have hostname && grep -qw -- "$bind" <<<"$(hostname -I 2>/dev/null)"; then pass "BIND_ADDR $bind is an address of this server"
  else fail "BIND_ADDR=$bind is not an address of this server ($(hostname -I 2>/dev/null | xargs)); a copied value from the other server makes the container exit"; fi
  if [[ "$ROLE" == "be" ]]; then
    # Cloned production mounts in /etc/fstab would mount at the next boot and let the pilot write into production.
    local prod_mounts; prod_mounts="$(grep -E '^[^#]*[[:space:]](cifs|nfs|nfs4)[[:space:]]' /etc/fstab 2>/dev/null | grep -vi pilot || true)"
    local sf=fail; [[ "$(env_get "$COMPOSE_ENV" SHARED_SERVER | tr '[:upper:]' '[:lower:]')" == "true" ]] && sf=note
    local exim_mount; exim_mount="$(echo "$prod_mounts" | grep -i '/EXIM' || true)"
    [[ -n "$exim_mount" ]] && fail "/etc/fstab mounts the EOS production folder (APPs/EXIM): $(echo "$exim_mount" | awk '{print $2}' | tr '\n' ' ')"
    [[ -z "$prod_mounts" ]] && pass "no non-pilot network mounts in /etc/fstab" || $sf "/etc/fstab has network mounts that are not pilot folders (cloned from Zone A?): $(echo "$prod_mounts" | awk '{print $2}' | tr '\n' ' ')"
    local syno="${SYNOLOGY_IP:-172.30.1.94}"
    if [[ "$(env_get "$COMPOSE_ENV" STORAGE_REQUIRE_MOUNT)" != "false" ]]; then
      if timeout 5 bash -c "exec 3<>/dev/tcp/$syno/445" 2>/dev/null; then pass "Synology $syno:445 reachable"; else fail "Synology $syno:445 not reachable (route, security group, SMB)"; fi
    fi
  fi
}

# Two backends double the database connections: nodes x PG_POOL_MAX must fit the instance with room to spare.
check_connection_budget() {
  [[ "$ROLE" == "be" && -f "$BACKEND_ENV" ]] || return 0
  local url pool nodes max budget
  url="$(env_get "$BACKEND_ENV" DATABASE_URL)"; [[ -n "$url" ]] || return 0
  pool="$(env_get "$COMPOSE_ENV" PG_POOL_MAX)"; pool="${pool:-10}"
  nodes="${PREFLIGHT_BACKEND_NODES:-2}"
  max="$(psql_url "$url" -Atc "SHOW max_connections" 2>/dev/null | tr -d '[:space:]')"
  if [[ ! "$max" =~ ^[0-9]+$ ]]; then note "could not read max_connections from the database; check $nodes x PG_POOL_MAX=$pool by hand"; return; fi
  budget=$(( nodes * pool ))
  if (( budget > max - 5 )); then fail "$nodes backends x PG_POOL_MAX=$pool = $budget connections, but max_connections is $max"
  elif (( budget * 2 > max )); then note "$nodes backends x PG_POOL_MAX=$pool = $budget of $max connections: other apps on this instance share the rest"
  else pass "connection budget: $nodes x $pool = $budget of $max"; fi
}

# The database password goes into a URL: unencoded special characters break node-postgres
# ("Cannot read properties of undefined (reading 'searchParams')").
check_db_url_encoding() {
  [[ "$ROLE" == "be" && -f "$BACKEND_ENV" ]] || return 0
  local url rest cred pass_
  url="$(env_get "$BACKEND_ENV" DATABASE_URL)"; [[ -n "$url" ]] || return 0
  rest="${url#*://}"; cred="${rest%@*}"
  [[ "$rest" == *@* && "$cred" == *:* ]] || return 0
  pass_="${cred#*:}"
  if [[ "$pass_" =~ ^([A-Za-z0-9._~-]|%[0-9A-Fa-f]{2})*$ ]]; then pass "database password is URL-safe"
  else fail "DATABASE_URL password has characters that must be percent-encoded (@ : / ? # % space ...): encode it, e.g. node -e \"console.log(encodeURIComponent(process.argv[1]))\" 'the-password'"; fi
}

check_registry() {
  local code; code="$(curl -sS -m 10 -o /dev/null -w '%{http_code}' https://registry-1.docker.io/v2/ 2>/dev/null || true)"
  if [[ "$code" =~ ^(200|401)$ ]]; then pass "Docker Hub reachable (base images)"; else fail "Docker Hub not reachable (HTTP ${code:-none}); image builds will fail (SNAT entry?)"; fi
}

log "pre-flight for role '$ROLE' (settings in $PILOT_DIR, code in $REPO_DIR)"
check_tools
check_settings_files
[[ "$ROLE" == "be" ]] && check_isolation_be
check_ports
check_subnet
check_network
check_registry
check_host_network
check_db_url_encoding
check_connection_budget
check_storage_be
check_clean_server

echo
if (( FAILS > 0 )); then
  printf '%s%d check(s) failed, %d warning(s). Fix the failures before releasing.%s\n' "$C_BAD" "$FAILS" "$WARNS" "$C_OFF"
  exit 1
fi
printf '%sAll checks passed (%d warning(s)).%s\n' "$C_OK" "$WARNS" "$C_OFF"
