#!/usr/bin/env bash
# Rolling release of the pilot build. Builds the image, keeps the old one as :prev, runs migrations ONCE, then
# replaces the backend containers one at a time, each only after the previous one reports ready.
#
#   ./release.sh be [--rollback]     # backend server: migrate, then backend, then backend-2
#   ./release.sh fe [--rollback]     # frontend server
#
# Set SKIP_PREFLIGHT=1 to skip the pre-flight run (not recommended).

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROLE="${1:-}"; role_ok "$ROLE"
MODE="${2:-release}"
if [[ "$ROLE" == "be" ]]; then IMAGE="eos-backend"; else IMAGE="eos-frontend"; fi
cd "$REPO_DIR"

port_of() { env_get "$PILOT_DIR/compose.env" "$1"; }

be_services() {
  printf 'backend\n'
  if [[ "$(env_get "$PILOT_DIR/compose.env" PILOT_TWO | tr '[:upper:]' '[:lower:]')" == "true" ]]; then printf 'backend-2\n'; fi
}
svc_port() { if [[ "$1" == "backend" ]]; then port_of BACKEND_PORT; else port_of BACKEND_PORT_2; fi; }

rollout_be() {
  local tag="$1" svc port
  export EOS_IMAGE_TAG="$tag"
  # The mail catcher runs on ONE backend server; the other zone points SMTP_HOST at it by address.
  if [[ "$(env_get "$PILOT_DIR/backend.env" SMTP_HOST)" == "mailpit" ]]; then dc be up -d --no-deps mailpit; fi
  for svc in $(be_services); do
    port="$(svc_port "$svc")"
    log "replacing $svc (port $port) with image $IMAGE:$tag"
    dc be up -d --no-deps --force-recreate "$svc"
    if ! wait_http "http://$(bind_host):$port/api/v1/health/ready" 120; then
      warn "$svc did not become ready in 120 s; the other backend is untouched."
      warn "logs: docker compose -p eos-pilot-be logs $svc   |   roll back: ./release.sh be --rollback"
      exit 1
    fi
    log "$svc ready"
  done
}

rollout_fe() {
  local tag="$1"
  export EOS_IMAGE_TAG="$tag"
  dc fe up -d --no-deps --force-recreate frontend
  wait_http "http://$(bind_host):$(port_of FRONTEND_PORT)/health" 90 || die "frontend did not become healthy"
  log "frontend healthy"
}

if [[ "$MODE" == "--rollback" ]]; then
  docker image inspect "$IMAGE:prev" >/dev/null 2>&1 || die "no $IMAGE:prev image to roll back to"
  log "rolling back $ROLE to $IMAGE:prev"
  if [[ "$ROLE" == "be" ]]; then rollout_be prev; else rollout_fe prev; fi
  log "rollback done. Note: database migrations are not rolled back."
  exit 0
fi

if [[ "${SKIP_PREFLIGHT:-0}" != "1" ]]; then "$SCRIPT_DIR/preflight.sh" "$ROLE" || die "pre-flight failed"; fi

TAG="$(git rev-parse --short HEAD)"
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
log "releasing $BRANCH @ $TAG to the $ROLE node"
if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then warn "the checkout has uncommitted changes; the image is built from the working tree"; fi

export EOS_IMAGE_TAG="$TAG"
if docker image inspect "$IMAGE:current" >/dev/null 2>&1; then docker tag "$IMAGE:current" "$IMAGE:prev"; log "kept previous image as $IMAGE:prev"; fi

log "building $IMAGE:$TAG"
# Both backend services use the same image tag: build it once (building both at the same time fails with
# "image ... already exists"). A tag left over from a failed build is removed first (same error).
docker rmi -f "$IMAGE:$TAG" >/dev/null 2>&1 || true
if [[ "$ROLE" == "be" ]]; then dc be build backend; else dc "$ROLE" build; fi

if [[ "$ROLE" == "be" ]]; then
  log "running migrations once (one-off container, takes the migration lock)"
  dc be run --rm --no-deps -e RUN_MIGRATIONS_ON_START=true --entrypoint npm backend run migrate:prod
  rollout_be "$TAG"
else
  rollout_fe "$TAG"
fi

docker tag "$IMAGE:$TAG" "$IMAGE:current"
log "release $TAG done on the $ROLE node"
dc "$ROLE" ps
