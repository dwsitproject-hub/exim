# EOS Zone B pilot runbook

Isolated pilot of the HA build on the two Zone B servers, completely cut off from production. Follows the guideline's
"Zone B pilot recipe". Plan: [docs/HA-PLAN.md](../../docs/HA-PLAN.md). Start with [DEPLOY-STEPS.md](DEPLOY-STEPS.md) (order of work for Zone A Test + Zone B), [TEST-STEPS.md](TEST-STEPS.md), [PILOT-RESULTS.md](PILOT-RESULTS.md) and [INFRA-REQUEST.md](INFRA-REQUEST.md); this page documents the scripts. Production: [docs/HA-PRODUCTION-CUTOVER.md](../../docs/HA-PRODUCTION-CUTOVER.md). Checklist: [docs/HA-CHECKLIST.md](../../docs/HA-CHECKLIST.md).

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
sudo git clone <repo-url> /opt/exim && cd /opt/exim && git checkout feat/ha-zone-b
sudo mkdir -p /opt/eos-pilot/certs && sudo chown -R "$USER" /opt/eos-pilot
cp deploy/zone-b-pilot/examples/compose.env.example /opt/eos-pilot/compose.env
chmod 600 /opt/eos-pilot/*.env
```

1. **Backend server.** Fill `/opt/eos-pilot/compose.env`, create `/opt/eos-pilot/backend.env` from `examples/backend.env.example`, put the CA file at `/opt/eos-pilot/certs/apsaradb-ca.pem`. Generate fresh secrets (`openssl rand -base64 48`); never reuse production values.
   ```bash
   cd /opt/exim/deploy/zone-b-pilot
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

## Layout from guideline v4: one backend per server, Zone A Test + Zone B

The guideline runs **one** backend container on each backend server (BE Zone A Test 172.28.85.51, BE Zone B 172.28.96.51) and one frontend on each frontend server (172.28.85.50, 172.28.96.50). Two backends on one server (`PILOT_TWO=true`) is only the fallback while Zone A Test is not available.

Per server, in `/opt/eos-pilot/compose.env`:

- `PILOT_TWO=false`
- `BIND_ADDR=<this server's own private IP>`: ports are published on that address only, not on every interface. Never copy this value from the other server (the container would exit with code 255).
- BE Zone B (first backend server): `MAILPIT_SMTP_BIND=172.28.96.51` and `SMTP_HOST=mailpit`. This server runs the one shared mail catcher.
- BE Zone A Test: `SMTP_HOST=172.28.96.51` in `backend.env`, `MAILPIT_SMTP_BIND` left at `127.0.0.1` (no Mailpit here). Security group: allow TCP 1025 on BE Zone B from 172.28.85.51 only. Preflight checks that the catcher answers.
- Both backends: the same `JWT_ACCESS_SECRET`, the same `DATABASE_URL`, each with its own `BIND_ADDR`.
- Frontends: `BACKEND_INTERNAL_URLS=http://172.28.92.68:<listener-port>,http://172.28.103.207:<listener-port>` (the ALB internal listener in both zones). Before the ALB exists, point it at the two backends directly. An address that fails twice is skipped for 10 s; a failed GET goes to the next address, a POST is re-sent only if nothing reached a backend.
- Files: once the folders are the Synology share, set `STORAGE_REQUIRE_NETWORK_FS=true`. `/api/v1/health/ready` then also checks the file system type from `/proc/self/mountinfo` and reports it (`"files":"cifs"`); a local folder that only has the marker file is rejected. Keep it `false` while testing with local folders.

`release.sh` waits on the bind address, so it works with `BIND_ADDR` set. Release one server at a time (drain it in the ALB first: weight 0, wait 30 s).

`copy-db.sh` now also empties `email_verification_tokens` and `password_reset_tokens` (live links of real users) next to `refresh_tokens`, and prints row counts, production against the copy. EOS sends mail directly and has no outgoing queue to empty; every outward job is switched off by the env flags that preflight enforces.

## Preflight, cross-zone proof and the guideline's tests T1 to T11

**Preflight (`./preflight.sh be|fe`) now also checks** (Linux servers): the routes to an office address and to the Synology leave through the gateway and not a Docker bridge; no Docker network inside the office/site ranges (cloned from Zone A); `BIND_ADDR` is an address of this server; no non-pilot network mounts in `/etc/fstab`; Synology port 445 reachable; Docker Hub reachable; the database password is URL-safe (percent-encoded); and two backends x `PG_POOL_MAX` fit `max_connections`. Override the probe addresses with `PREFLIGHT_OFFICE_IP`, `SYNOLOGY_IP`, `PREFLIGHT_BACKEND_NODES`.

**T1, cross-zone app checks** (on BE Zone B): `HA_NODE1=http://172.28.96.51:13001 HA_NODE2=http://172.28.85.51:13001 PILOT_USER=... PILOT_PASS=... ./run-checks.sh app` adds four checks to the nine single-node ones: both backends ready with the same file store, a sign-in on node 1 is accepted by node 2, a session saved by node 1 is refreshed by node 2 and back, and a sign-out on node 2 is seen by node 1 (13 of 13 expected).

**Tests through the ALB.** Set `PILOT_ALB_URL` (the test hostname with a hosts-file line, or the ALB address plus `PILOT_ALB_HOST=eos-pilot.kpndomain.com`). They need only `curl`, so they run from an office laptop (git bash or WSL) or any server in the VPC.

| Test | Command | Where |
|------|---------|-------|
| ALB spread (40 requests, optional `PILOT_ALB_ZONEB_URL` for the Zone B address) | `./run-checks.sh spread` | laptop |
| T2 one frontend down | `./run-checks.sh outage fe` | on a frontend server; it stops the container for you and runs the loop |
| T3 one backend down | `./run-checks.sh outage be` | on a backend server |
| T4 every backend down (502 while down, 200 right after the start) | `./run-checks.sh outage be 30 1000` on both backend servers at the same time | both BE |
| T5 Zone B outage (a few failures for at most about 8 s) | `outage fe 30 40` on FE Zone B and `outage be 30 40` on BE Zone B at the same time | FE + BE Zone B |
| T6 database connections dropped | `./run-checks.sh dbdrop` | BE |
| T7 files across zones | `./run-checks.sh files`, then `./run-checks.sh files-verify <name>` on the other backend (or `PILOT_PEER_SSH=user@host` for both steps), then upload a file in the app and list it on both | both BE |
| T8 jobs run once | the jobs are off in the pilot; trigger them by hand if you enable one and check Mailpit and both backend logs (`./run-checks.sh mail`) | BE |
| T9 users stay signed in | add `PILOT_USER` and `PILOT_PASS` to the loop or outage run: it then calls `/auth/me` signed in | any |
| T10 backends closed to users | `PILOT_CLOSED_TARGETS="172.28.96.51:13001 172.28.85.51:13001 172.28.92.68:<listener-port> 172.28.103.207:<listener-port>" ./run-checks.sh closed` | **office laptop** |
| T11 production untouched | `./run-checks.sh prod before` at the start, `./run-checks.sh prod after` at the end | every server |

`./run-checks.sh loop 60` runs the request loop alone while you stop and start things by hand. Every run saves its output under `/opt/eos-pilot/results/` (or `./eos-pilot-local/results/` on a laptop) for the write-up.
