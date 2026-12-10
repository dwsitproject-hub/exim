# EOS — High Availability Plan (Zone A + Zone B)

Based on *HA, API GW, Redis & DRC — Application Team Guideline v4* (1 Dec 2026). Branch: `feat/ha-zone-b`.
Companion: [HA-CHECKLIST.md](HA-CHECKLIST.md). Reference app: PM Tool, branch `HA` of Project-Management-V2.0 (copy its pilot scripts, do not start from scratch).

## 1. Target

Two frontend and two backend nodes (one of each per zone) behind the ALB. Users reach only the frontend. The Next.js `/api/backend` route proxies to the backend through the ALB internal listener, which spreads requests across both backends. Losing any single node keeps EOS up. Nothing changes for production users until cutover: every change sits behind an env setting whose default is today's behaviour.

## 2. Audit result (EOS vs R1–R10)

Stack: Node 20 / Express 4 / TypeScript / raw `pg`; Next.js 14 (`npm run start`). No Redis, no nginx in the repo, no ORM.

| # | Status | Finding | Fix |
|---|--------|---------|-----|
| R1 | Pass | No TLS in app. `TRUST_PROXY` default 1 assumes Next is the only hop | Set `TRUST_PROXY=2` (ALB + Next) after verifying real client IP |
| R2 | Partial | Fixed `container_name` in every compose file; ports bind all interfaces | Drop `container_name`; HA compose files |
| R3 | Pass (config) | Backend serves only `/api/v1/*` + `GET /`. Next route `frontEnd/app/api/backend/[...path]/route.ts` proxies to `BACKEND_INTERNAL_URL` | Point `BACKEND_INTERNAL_URL` at the ALB internal listener; `BACKEND_API_ONLY` switch to drop `GET /` |
| R4 | **Fail** | `_drafts/` stored in local `./uploads-draft` (per node, no volume). Rate limiter uses in-memory store | Draft path onto the Synology mount; shared rate-limit store (or accept per-node limits, see D-3) |
| R5 | **Fail** | PO polling (Syncera), ETA reminder, DHM sync, Coupa ingest/processor all run on every node, no locks | Postgres advisory lock per tick (`pg_try_advisory_lock`) |
| R6 | N/A | No Redis | Not needed for sessions (JWT + DB refresh tokens). Only needed if a global rate limit is required |
| R7 | Partial | No `pool.on('error')`; TLS verify off by default; migrations run in container CMD with no lock | Pool error handler; `DATABASE_SSL` + CA; advisory lock in `run-migrations.ts`; budget `max_connections` (pool max 20 x 2 nodes) |
| R8 | Pass (minor) | No fixed IPs. Compose network not pinned | Pin subnet outside `172.16.0.0/12` (register with Infra) |
| R9 | Partial | Images built on host; `.env` files required; unlocked migrations | Settings in `/opt/eos/`, build and tag images, idempotent schema step |
| R10 | **Fail** | Staging runs `NODE_ENV=development`, other CORS/cookie settings and mount path | One HA compose file, per-environment env files, same keys |
| Extra | Fail | `/api/v1/health` returns 200 even if DB is down; no live/ready; SIGTERM never calls `server.close()`; frontend runs via `npm` as PID 1 | `/health/live`, `/health/ready` (503), graceful stop, FE `/health`, `node` as PID 1 or `tini` |

Also: `eos_import_data.sql` is committed with business data and user names; review before it reaches a shared repo. `DATABASE_SSL_REJECT_UNAUTHORIZED` defaults to false.

## 3. Open decisions to confirm before coding

- **D-1 Worker model (R5)**: advisory locks on every node (recommended, simplest, safe if a node dies), or one designated worker node with the `*_ENABLED` flags on in one zone only.
- **D-2 Draft storage (R4)**: Synology mount subfolder (recommended, matches D2 in the guideline). Zone B route to the Synology must exist first.
- **D-3 Rate limiting**: keep per-node limits (effective limit is 2x) or add Redis. Recommendation: keep per-node for now; no Redis dependency.
- **D-4 Internal listener name/port** for FE to BE (guideline D3, owned by Infra; PM used port 13000).
- **D-5 SSO redirect**: `OIDC_REDIRECT_URI` is a single URL. Use the ALB hostname; ask the Hub owner to register it for the test hostname and for production.

## 4. Implementation phases (on `feat/ha-zone-b`)

Each phase ends in a gate. Do not start the next before the gate passes.

### Phase 0 — Baseline (0.5 day)
Score R1–R10 (done above), list every hostname, port, job, file path and outside system, send to HA lead. Gate: HA lead reviewed. Collect from Infra: free ports on Zone B servers, the Docker `/24` for EOS, the ALB internal listener port.

### Phase 1 — Code changes, defaults unchanged (3–5 days)
1. **Health**: `/api/v1/health/live` (process up) and `/api/v1/health/ready` (DB `SELECT 1` + storage mount reachable, else 503). Keep existing `/api/v1/health` unchanged. FE: `/health` route returning 200.
2. **Graceful stop** in `backend/src/index.ts` and `server.ts`: keep the `http.Server`, on SIGTERM fail ready, `server.close()`, stop jobs, close pool, exit within ~25 s. Add SIGINT. Frontend container: run `node server`/`next start` directly (not via `npm`) so signals arrive.
3. **Job locks** (`backend/src/shared/job-lock.ts`): `withJobLock(key, fn)` using `pg_try_advisory_lock` on a dedicated connection, released in `finally`. Wrap each tick of: PO polling, ETA reminder (also dedupe by date in DB, not process memory), DHM sync, Coupa ingest, Coupa processor. Flag `JOB_LOCKS_ENABLED` (default `false` today; set `true` in HA envs).
4. **DB**: `pool.on('error')` handler; `DATABASE_SSL_CA_PATH` support (CA file from env); advisory lock around the migration runner; make migrate+seed a one-off step (`npm run migrate:prod`) via `RUN_MIGRATIONS_ON_START` (default `true` today, `false` in HA); `PG_POOL_MAX` from env (HA: 10).
5. **Storage**: `STORAGE_DRAFT_LOCAL_PATH` must live under the shared mount; readiness fails if the mount marker is missing (`STORAGE_REQUIRE_MOUNT=true`).
6. **Config**: `BACKEND_API_ONLY=true` removes the `GET /` banner and anything non-API; weak/default `JWT_*` secrets refuse to start in production; `TRUST_PROXY` documented as hop count.
7. **Compose**: new `docker-compose.ha.backend.yml` and `docker-compose.ha.frontend.yml` (no `container_name`, pinned subnet `EOS_SUBNET`, healthchecks, `stop_grace_period: 30s`, two backend services `backend-1`/`backend-2` for the pilot, one per node in production). Align staging with production (R10): same images and env key names.
8. **Check script**: `backend/scripts/ha-check.js` run inside the image (health live/ready, lock behaviour with two clients, draft path shared, migration lock, pool error recovery after `pg_terminate_backend`).

Gate: deployed to today's staging with no new env set and nothing changes for users; `ha-check.js` green.

### Phase 2 — Two-node test (1 day)
Two backend containers on one DB, frontend pointing at both. Save on one node and read on the other; upload a draft on A and open it on B; stop one backend mid-use; verify each job ran once (audit tables / logs); verify no duplicate ETA notifications. Gate: no errors, no duplicate jobs.

### Phase 3 — Isolated Zone B pilot (about 1 day once the network is ready)
Zone B servers (FE `172.28.96.50`, BE `172.28.96.51` per the guideline; confirm before use). Everything cut off from production:

| Thing | Pilot setting |
|-------|---------------|
| Database | `eos_pilot` on the staging RDS, restored from a production dump |
| E-mail | Mailpit, UI on `127.0.0.1:8025` |
| DWS Hub SSO | Off; local password login |
| Integrations | Syncera, Coupa, DHM all **disabled** (`*_ENABLED=false`); verify with the stub/mock only. Otherwise the pilot talks to real partners |
| Files | Own Synology folder, never the production share |
| Ports/subnet | Checked with `ss -ltn` and routes first; pinned subnet |
| Settings | `/opt/eos-pilot/` (`.env`, secrets) separate from the code checkout `/opt/exim` |

Steps: (1) `docker ps -a` and `crontab -l` on both nodes, remove anything cloned from Zone A; (2) clone repo, check out `feat/ha-zone-b`; (3) fill `/opt/eos-pilot/`; (4) pre-flight (copy PM's `preflight.sh`); (5) create empty DB, restore dump (copy PM's `copy-db.sh`), stop on real errors; (6) rolling release BE then FE (PM's `release.sh`: build, keep `:prev`, migrate once, replace BE one at a time after healthy); (7) local sign-in for testers; (8) run `ha-check.js`, failover loop (80 requests, stop one BE), DB drop test, mail catcher shows each mail once; (9) write results to HA lead; (10) clean up (drop pilot DB, dumps, containers, `/opt/eos-pilot/`).
Gate: both BE healthy, failover passed, nothing reached production systems.

### Phase 4 — ALB onboarding with a test hostname (0.5–1 day)
Server group `eos-web` (FE servers, FE port, `HEAD /health`, expect 200, timeout 2 s, interval 2 s, thresholds 2, draining 30 s, no persistence); listener rule on HTTP:80 for `eos-test.kpndomain.com`; internal listener (D-4) to BE group with health `GET /api/v1/health/ready`, request timeout 120 s, idle 75 s; FE `BACKEND_INTERNAL_URL` = the ALB's Zone A and Zone B addresses on that port; security groups per role, BE ports open only to the ALB; ALB's own group with Allow FE then Deny 0.0.0.0/0. Hosts-file line on the laptop, prove through the ALB (40 marker requests split over both FEs; stop FE in one zone). Gate: traffic proven through the ALB from the office.

### Phase 5 — Production cutover (agreed window)
Infra points the real hostname to the ALB rule. Hub must have the production redirect URL registered before this. Gate: stop one FE and one BE and EOS still works; drafts and documents visible from both nodes; each job ran once.

### Phase 6 — Remove the old path
Host nginx vhost, hard-coded IPs, old Postgres/containers, host cron lines; keep the backup container on one node only.

## 5. Risks specific to EOS

- **Double-firing partner calls** (Syncera, Coupa, DHM): the pilot must never have real credentials.
- **Draft files** unreachable on the other node until the draft path is on the shared mount.
- **Uploads and PDF rendering** use temp files; fine, but give containers enough tmp space and a 120 s ALB request timeout.
- **JWT secrets** must be identical on all nodes; refresh tokens live in the DB, so a node loss does not log users out.
- **Backup job** (`docker-compose.backup.yml`) must run on one node only.
- **Migrations racing** on first start of two nodes: fixed by the lock plus one-off migrate step.

## 6. What I need from you / Infra to deploy to Zone B

Free ports and the `/24` for EOS on the Zone B servers, SSH access and permission to run the pilot there, the staging RDS host and permission to create `eos_pilot`, the Synology route from Zone B and a folder, and the ALB internal listener port. I cannot reach those servers from here, so deployment to Zone B is a runbook you or Infra run; I will prepare the compose files, env templates and scripts.

## 7. Phase 1 status (code on `feat/ha-zone-b`)

Implemented and verified locally (throwaway Postgres 16 + built backend image, two containers):

| Change | Where |
|--------|-------|
| `JOB_LOCKS_ENABLED` advisory locks on PO polling, ETA reminder, DHM sync | `backend/src/shared/job-lock.ts` and the three job files |
| Migration lock (two runners at once: one applies, the other skips, both succeed) | `backend/src/db/run-migrations.ts` |
| `pool.on('error')`, `PG_POOL_MAX`, `DATABASE_SSL_CA_PATH` | `backend/src/db/index.ts`, `pool-ssl.ts` |
| `/api/v1/health/live`, `/health/ready` (503 on DB down, mount missing, or shutting down) | `backend/src/modules/health/` |
| Graceful stop (`server.close()`, drain, 25 s cap, SIGINT), keep-alive above ALB idle | `backend/src/index.ts`, `server.ts` |
| `STORAGE_REQUIRE_MOUNT` marker check; `BACKEND_API_ONLY` | `backend/src/shared/storage/mount-check.ts`, `config`, `app/index.ts` |
| `RUN_MIGRATIONS_ON_START` entrypoint, `node` as main process, container healthchecks | `backend/docker-entrypoint.sh`, both Dockerfiles |
| FE `/health` | `frontEnd/app/health/route.ts` |
| HA compose files and settings template | `docker-compose.ha.*.yml`, `.env.ha.example` |
| Self-check | `npm run ha-check` (8 checks) |

Corrections to the audit while implementing:
- The ETA reminder already dedupes per user and shipment in `shipment_eta_notification_log`; the lock only stops concurrent ticks.
- The Coupa staging integration is loaded dynamically from `integration/coupa`, which is not in this repo, so no lock was added there. If that module is deployed separately, wrap its two timers with `withJobLock(JOB_LOCK_KEYS.coupaIngest | coupaProcessor, ...)`.
- Integration env names are `PO_POLLING_ENABLED`, `COUPA_STAGING_INTEGRATION_ENABLED`, `DHM_ENABLED`, `ETA_REMINDER_ENABLED` (the last defaults to **true**, so disable it explicitly in the pilot).
- The draft folder is a separate NAS folder (`/mnt/synology/EXIM/Drafts`) so drafts stay out of the filing root, as the code intends.

Not done yet: rate-limit store (kept per node, D-3), staging alignment (R10), `TRUST_PROXY=2` verification on a real ALB, pilot scripts (`preflight.sh`, `copy-db.sh`, `release.sh` from PM's `deploy/zone-b-pilot/`).

### Local two-node run (Docker: Postgres 16, two backends, frontend), results

| Check | Result |
|-------|--------|
| `npm run ha-check` | 9/9 |
| Two migration runners at once | one applies, one skips, both succeed |
| Draft written on node 1, read on node 2 | pass (shared volume) |
| Requests spread over both backends (via LB) | 20 / 20 |
| GET through the frontend while one backend is stopped | 80/80 OK |
| POST (login) through the frontend with one backend down | 10/10 OK; wrong password still returns 401, both down returns 502 |
| Weak or default JWT secret with `REQUIRE_STRONG_SECRETS=true` | refuses to start |
| PO polling across two nodes | 1 run per minute (before the `job_last_run` claim: 2 per minute) |

Bugs found by this run and fixed: (1) locks alone ran each interval job once per node; added the `job_last_run` claim; (2) the frontend proxy did not retry POST when a backend name did not resolve (`EAI_AGAIN`); (3) the proxy took only one backend address; it now accepts `BACKEND_INTERNAL_URLS`.

Not covered locally: DHM sync and ETA reminder jobs, a request that is in flight when a node stops, ApsaraDB TLS with the CA file, the Synology, the ALB, SSO.
