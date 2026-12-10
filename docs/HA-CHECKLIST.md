# EOS HA Implementation Checklist

Branch `feat/ha-zone-b`. Details in [HA-PLAN.md](HA-PLAN.md). Tick in order; do not start a phase before the previous gate passes.

## Decisions (confirm first)
- [ ] D-1 Job model: advisory locks on all nodes (recommended) or one worker node
- [ ] D-2 Draft files on the Synology mount
- [ ] D-3 Rate limit per node (no Redis) or Redis
- [ ] D-4 ALB internal listener name and port (Infra)
- [ ] D-5 Hub redirect URL for the test hostname and production

## Phase 0 — Baseline
- [x] Score R1–R10 (see plan)
- [ ] List hostnames, ports, jobs, file paths, outside systems
- [ ] Free ports and Docker `/24` for EOS on Zone B servers (from Infra)
- [ ] **Gate:** HA lead reviewed the list

## Phase 1 — Code and config (defaults = today's behaviour)
- [x] R1 `TRUST_PROXY` set to real hop count, client IP verified
- [x] R2 `container_name` removed; HA compose files created
- [x] R3 `BACKEND_API_ONLY`; FE `BACKEND_INTERNAL_URL` by name or ALB internal listener
- [x] R4 draft path on shared mount; mount marker check in readiness (create `.eos-mount` in both NAS folders)
- [ ] R4 rate limit decision applied
- [x] R5 `withJobLock` added and wrapped around: PO polling, ETA reminder, DHM sync, Coupa ingest, Coupa processor
- [x] R5 ETA reminder duplicates prevented: DB log table already dedupes; advisory lock stops concurrent ticks
- [ ] R5 backup container deployed on one node only
- [x] R7 `pool.on('error')` handler
- [x] R7 DB SSL mode + CA file from env
- [x] R7 migration advisory lock; migrations as one-off step
- [x] R7 `PG_POOL_MAX` from env; checked against RDS `max_connections`
- [x] R8 compose network pinned outside `172.16.0.0/12`
- [x] R9 settings in `/opt/eos/`, not in the code checkout; images tagged
- [ ] R10 staging uses the same images and env keys as production (`NODE_ENV`, CORS, cookies)
- [x] `/api/v1/health/live` and `/health/ready` (503 on DB or mount failure)
- [x] FE `/health` route and container healthchecks
- [x] Graceful stop (`server.close()`, fail ready, close pool, exit < 25 s); FE gets SIGTERM
- [x] Refuse default/weak `JWT_*` secrets (`REQUIRE_STRONG_SECRETS=true`); same values on all nodes (still to confirm on the servers)
- [x] `npm run ha-check` (backend/src/db/ha-check.ts) written and green locally; re-run in the Zone B pilot
- [ ] **Gate:** deployed to today's staging with no new env set, nothing changed for users

## Phase 2 — Two-node test
- [x] Two backends, one DB, FE pointing at both (local, Docker)
- [x] Save on node A, read on node B (draft file via the storage adapter; API-level save still to do on staging)
- [x] Upload a draft on A, open on B (adapter level, shared volume)
- [x] Stop one backend mid-use, app keeps working (GET 80/80, POST 10/10 through the FE)
- [x] Each job ran once per interval (PO polling: 1 run/min across 2 nodes). DHM sync and ETA reminder not exercised locally (need DHM credentials / ETA data)
- [ ] **Gate:** repeat on staging (real DB, DHM and ETA jobs, in-flight request during stop); local run passed

## Phase 3 — Isolated Zone B pilot
> Scripts: `deploy/zone-b-pilot/` (see its README). Order: `preflight.sh` → `copy-db.sh` → `release.sh be` → `create-pilot-user.sh` → `release.sh fe` → `run-checks.sh all` → `cleanup.sh`. Verified locally end to end (two backends + frontend, 80/80 failover, DB-drop, rollback, cleanup); not yet run on Zone B.
- [ ] `docker ps -a` and `crontab -l` clean on both Zone B nodes
- [ ] Repo cloned to `/opt/exim`, `feat/ha-zone-b` checked out
- [ ] `/opt/eos-pilot/` settings filled (no secrets in Git; no production secrets copied)
- [ ] Pilot isolation: own DB `eos_pilot`, Mailpit, SSO off, Syncera/Coupa/DHM disabled, own Synology folder
- [ ] Ports checked with `ss -ltn`; subnet checked against routes
- [ ] Pre-flight passes
- [ ] Database copied; no real restore errors
- [ ] Rolling release: BE then FE
- [ ] Local test sign-in created
- [ ] `ha-check.js` passes
- [ ] Failover: 80 of 80 requests succeed with one BE stopped
- [ ] DB drop (`pg_terminate_backend`): next request works
- [ ] Mailpit shows each e-mail once
- [ ] Write-up sent to HA lead
- [ ] Cleanup: pilot DB dropped, dumps deleted, containers and `/opt/eos-pilot/` removed
- [ ] **Gate:** both BE healthy, failover passed, nothing reached production systems

## Phase 4 — ALB onboarding (test hostname)
- [ ] Server group `eos-web` (FE port, `HEAD /health` 200, 2 s / 2 s / 2 / 2, draining 30 s, no persistence)
- [ ] Listener rule `eos-test.kpndomain.com` to `eos-web`; default action untouched
- [ ] Internal listener to BE group, health `GET /api/v1/health/ready`, timeout 120 s, idle 75 s
- [ ] FE `BACKEND_INTERNAL_URL` points at both zone addresses of the internal listener
- [ ] FE nginx/proxy keepalive shorter than ALB idle timeout
- [ ] Security groups per role; BE ports only from the ALB; ALB group has Allow FE then Deny 0.0.0.0/0
- [ ] Hosts-file line added on laptop, opened from office/VPN, then removed
- [ ] 40 marker requests split across both FEs
- [ ] Stop FE in one zone: app still loads
- [ ] **Gate:** traffic proven through the ALB from the office

## Phase 5 — Production cutover
- [ ] Hub production redirect URL registered; `OIDC_REDIRECT_URI` updated
- [ ] Partner allow-lists updated for new outgoing IPs (D7)
- [ ] Cutover window agreed; Infra points hostname at the ALB rule
- [ ] Stop one FE and one BE: still works
- [ ] Drafts and documents visible from both nodes
- [ ] Jobs ran once
- [ ] **Gate:** all above

## Phase 6 — Cleanup
- [ ] Remove host nginx vhost, hard-coded IPs, old Postgres/Redis containers, host cron lines

## Added after the first local two-node run
- [x] Interval jobs claim their slot in `job_last_run` (migration 097) so two nodes do not both run each interval
- [ ] Apply migration 097 on staging/pilot before enabling `JOB_LOCKS_ENABLED`
- [ ] Backup container on one node only (`docker-compose.backup.yml`)
- [ ] Route list for the API Gateway (external callers, e.g. DHM webhook) sent to Infra
- [ ] Hostname list (OIDC redirect, DHM webhook callback, CORS origins) sent to Infra
- [ ] Check `initPoItemUnitRegistry` (in-memory, loaded at boot) for staleness across nodes
- [ ] Set `COOKIE_SECURE=false` for the HTTP-only ALB test hostname, back to `true` at cutover
- [ ] Confirm backend keep-alive (80 s) against the real ALB idle timeout (75 s)
- [ ] Check `PG_POOL_MAX x nodes` against RDS `max_connections`
- [ ] Check whether EOS sends e-mail; if so add a mail catcher to the pilot

## Guideline v4 alignment (rev 56, 8 Dec)
- [x] BIND_ADDR: ports published on the server private IP (default 0.0.0.0 keeps today)
- [x] One backend per server layout (PILOT_TWO=false) and shared Mailpit across zones (preflight checks reachability)
- [x] Frontend proxy skips an address for 10 s after 2 failures (max_fails=2, fail_timeout=10s); idle sockets close after about 4 s, below the ALB 75 s
- [x] /health/ready can require a network file system and reports it (STORAGE_REQUIRE_NETWORK_FS)
- [x] copy-db: sign-in and e-mail links cleared, row counts shown
- [x] Preflight: routes, Docker networks in office ranges, BIND_ADDR, fstab mounts, Synology 445, Docker Hub, URL-safe DB password, connection budget
- [x] Cross-zone ha-check (HA_NODE1/HA_NODE2): token and session shared, sign-out seen by the other node
- [x] run-checks: loop, outage fe|be (T2-T5), spread, closed (T10), files (T7), prod before/after (T11)
- [x] Runbook for Zone A Test + Zone B (phases 1-9, Synology mount, ALB settings): deploy/zone-b-pilot/DEPLOY-STEPS.md (+ TEST-STEPS.md, PILOT-RESULTS.md, INFRA-REQUEST.md)
- [x] Route inventory with API Gateway candidates: docs/API-ROUTES.md
- [x] Production cutover plan (job handover, drafts, DHM webhook hazards): docs/HA-PRODUCTION-CUTOVER.md
- [ ] Still open: production release script; TRUST_PROXY hop count measured on the real path; decisions D3, D8-D11
