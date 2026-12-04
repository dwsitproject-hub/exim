#!/bin/sh
# EOS backend entrypoint.
#   RUN_MIGRATIONS_ON_START=true  (default, today's behaviour) migrate + optional seed on every start.
#   RUN_MIGRATIONS_ON_START=false (HA)  skip; run migrations once as a release step before the nodes start:
#       docker compose run --rm --no-deps backend npm run migrate:prod
# Migrations take a Postgres advisory lock, so two nodes starting together are safe either way.
set -e

if [ "${RUN_MIGRATIONS_ON_START:-true}" = "true" ]; then
  npm run migrate:prod
  if [ -n "$SEED_ADMIN_EMAIL" ] && [ -n "$SEED_ADMIN_PASSWORD" ]; then
    npm run seed:prod || true
  fi
fi

# exec: node becomes PID 1's child-of-nothing, so SIGTERM from `docker stop` reaches it for a graceful drain.
exec node dist/index.js
