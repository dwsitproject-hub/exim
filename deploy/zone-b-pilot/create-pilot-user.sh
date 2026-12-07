#!/usr/bin/env bash
# Create (or reset) a local sign-in for testers in the pilot database. SSO is off in the pilot.
#
#   ./create-pilot-user.sh tester@energi-up.com          # prints a generated password ONCE
#   PILOT_PASSWORD='...' ./create-pilot-user.sh tester@energi-up.com
#
# Run on the backend server after release.sh be. The seed is idempotent.

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
EMAIL="${1:-}"; [[ -n "$EMAIL" ]] || die "usage: $0 <email>"
GENERATED=0
if [[ -z "${PILOT_PASSWORD:-}" ]]; then
  PILOT_PASSWORD="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-20)Aa1!"
  GENERATED=1
fi
export EOS_IMAGE_TAG="${EOS_IMAGE_TAG:-current}"
dc be run --rm --no-deps -e RUN_SEED=true -e SEED_ADMIN_EMAIL="$EMAIL" -e SEED_ADMIN_PASSWORD="$PILOT_PASSWORD" \
  --entrypoint npm backend run seed:prod
if (( GENERATED == 1 )); then log "sign-in: $EMAIL / $PILOT_PASSWORD   (shown once; not stored)"; fi
