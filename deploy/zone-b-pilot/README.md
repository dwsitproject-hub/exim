# EOS Zone B pilot runbook

Isolated pilot of the HA build on the two Zone B servers, completely cut off from production. Follows the guideline's
"Zone B pilot recipe". Plan: [docs/HA-PLAN.md](../../docs/HA-PLAN.md). Checklist: [docs/HA-CHECKLIST.md](../../docs/HA-CHECKLIST.md).

| Server | Role | Address in the plan |
|--------|------|---------------------|
| Zone B frontend | `fe` | 172.28.96.50 (confirm with Infra) |
| Zone B backend | `be` (two backend containers + Mailpit) | 172.28.96.51 (confirm with Infra) |

Scripts (run from `deploy/zone-b-pilot/` in the checkout; they need `bash`, `docker` with the compose plugin, `curl`, `git`):

| Script | What it does |
|--------|--------------|
| `preflight.sh be\|fe` | Refuses to continue on unfilled settings, anything that could touch production, taken ports, subnet clashes, no Internet or DB, missing NAS marker, leftovers cloned from Zone A |
| `copy-db.sh` | Creates the empty `eos_pilot*` database, restores a production dump into it, clears copied login sessions |
| `release.sh be\|fe [--rollback]` | Builds, keeps the old image as `:prev`, runs migrations once, replaces containers one at a time after each is ready |
| `create-pilot-user.sh <email>` | Local sign-in for testers (SSO is off) |
| `run-checks.sh app\|failover\|dbdrop\|mail\|all` | The pilot's proof; output saved under `/opt/eos-pilot/results/` |
| `cleanup.sh be\|fe` | Drops the pilot database, removes containers, images, dumps |

## Before you start (needs other people)

- [ ] Infra: free ports and a `/24` for EOS on each Zone B server (never `172.16.0.0/12`); servers started **empty** (nothing cloned from Zone A)
- [ ] Infra: NAT/Internet from Zone B; route to the staging RDS; ApsaraDB CA file
- [ ] **Using the existing staging DB (`eos_staging`)?** Skip the DBA item below and Step 2 (`copy-db.sh`): put the staging `DATABASE_URL` in `backend.env`. See "Using the staging database" at the end.
- [ ] DBA (own-copy option only): an `eos_pilot` database allowed on the **staging** RDS, an account that can create it, and a **read-only** account on the production database for the dump
- [ ] Network/Infra (optional for a first run): Synology route from Zone B and two folders with a `.eos-mount` file. Without it set `STORAGE_REQUIRE_MOUNT=false` in `compose.env`; shared-file behaviour is then not proven.

## Steps

On **both** servers:

```bash
sudo git clone <repo-url> /opt/EOS && cd /opt/EOS && git checkout feat/ha-zone-b
sudo mkdir -p /opt/eos-pilot/certs && sudo chown -R "$USER" /opt/eos-pilot
cp deploy/zone-b-pilot/examples/compose.env.example /opt/eos-pilot/compose.env
chmod 600 /opt/eos-pilot/*.env
```

1. **Backend server.** Fill `/opt/eos-pilot/compose.env`, create `/opt/eos-pilot/backend.env` from `examples/backend.env.example`, put the CA file at `/opt/eos-pilot/certs/apsaradb-ca.pem`. Generate fresh secrets (`openssl rand -base64 48`); never reuse production values.
   ```bash
   cd /opt/EOS/deploy/zone-b-pilot
   ./preflight.sh be
   ```
2. **Copy the database** (backend server):
   ```bash
   SRC_DATABASE_URL='postgres://readonly:...@<prod-rds>:5432/<prod-db>?sslmode=require' ./copy-db.sh
   ```
3. **Release the backend** (migrations once, then `backend`, then `backend-2`, each after it is ready), then create a tester:
   ```bash
   ./release.sh be
   ./create-pilot-user.sh tester@energi-up.com        # prints the password once
   ```
4. **Frontend server.** Create `/opt/eos-pilot/frontend.env` from `examples/frontend.env.example` (both backend addresses), then:
   ```bash
   ./preflight.sh fe
   ./release.sh fe
   ```
5. **Run the checks** (backend server; `PILOT_FE_URL` is the frontend server):
   ```bash
   export PILOT_FE_URL=http://<frontend-address>:<FRONTEND_PORT> PILOT_USER=tester@energi-up.com PILOT_PASS='...'
   ./run-checks.sh all
   ```
   Pass criteria: `ha-check` all green; failover 80/80; request after the DB drop succeeds; Mailpit shows each e-mail once; nothing reached a production system (check the pilot DB name, that the integrations are off, and that no real e-mail was sent).
6. **Write up** the results (use the saved output) and send them to the HA lead. This is the Gate 4 evidence.
7. **Clean up** when done: `./cleanup.sh be` and `./cleanup.sh fe`, then `--remove-settings` after the write-up is sent.

## Rules the scripts enforce

- The pilot database must be named `eos_pilot*` or be the staging database `eos_staging*`; the source of `copy-db.sh` must not be.
- `PO_POLLING_ENABLED`, `DHM_ENABLED`, `COUPA_STAGING_INTEGRATION_ENABLED`, `ETA_REMINDER_ENABLED` must be `false`; `OIDC_*` empty; `SMTP_HOST=mailpit`.
- The files folder must be a pilot folder, not the production share.
- Settings live in `/opt/eos-pilot/`, never in Git; the code checkout is separate, so `git pull` never overwrites them.

## Roll back

`./release.sh be --rollback` (or `fe`) puts the previous image back. Database migrations are not rolled back; the pilot database is disposable, so `copy-db.sh --recreate` resets it.

## Using the staging database (eos_staging) instead of a copy

Set `DATABASE_URL` in `backend.env` to the staging RDS database and skip `copy-db.sh`. Everything else is the same. What changes:

- The pilot shares data with the staging app. Keep `PO_POLLING_ENABLED`, `DHM_ENABLED`, `COUPA_STAGING_INTEGRATION_ENABLED`, `ETA_REMINDER_ENABLED` = `false`, otherwise pilot and staging both run jobs and send mail. Preflight enforces this.
- `release.sh be` runs migrations on staging (adds `097_job_last_run`; additive and harmless to the staging app). Do not run it while staging is being released.
- `create-pilot-user.sh` adds one admin user to staging; delete it afterwards.
- `cleanup.sh be` removes containers, images and dumps but never drops the staging database.
- Tester writes (shipments, uploads) land in staging data; use test records only, and use the pilot NAS folders, not the staging ones.
