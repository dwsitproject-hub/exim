# EOS: production cutover with zero downtime

EOS version of guideline v4 phases 10 and 11. Do this only after the two-zone test passed ([../deploy/zone-b-pilot/DEPLOY-STEPS.md](../deploy/zone-b-pilot/DEPLOY-STEPS.md),
tests T1 to T12 written up and accepted by the HA lead). It is a plan, like the guideline's: nothing here has been run on production.

The new production path is built **beside** today's production on new ports, tested on the real hostname by testers only, and then
switched at today's entry point (the host nginx vhost) with a graceful reload. Requests in flight finish on the old path, nobody is
signed out, and rollback is the same reload in reverse. A DNS change is not used for the switch: it leaves part of the users on the
old backend until their cache expires, and two code versions would then write to the same database.

Production nodes: ECS-App 172.28.80.50 (frontend) and ECS-DB 172.28.80.51 (backend) in Zone A; ZoneB-ECS-App 172.28.96.50 and
ZoneB-ECS-DB 172.28.96.51 in Zone B. Today EOS runs one frontend (`docker-compose.production.frontend.yml`, port 3020) and one
backend (`docker-compose.production.backend.yml`, port 3003) in Zone A.

## Three EOS-specific hazards (read first)

1. **Two backends must not run jobs at the same time.** The old backend has no job locks. If the new backends run PO polling, DHM
   sync or ETA reminders while the old one still does, every job runs twice (duplicate reminders, duplicate partner calls). So:
   build the new backends with `PO_POLLING_ENABLED`, `DHM_ENABLED`, `COUPA_STAGING_INTEGRATION_ENABLED` and `ETA_REMINDER_ENABLED`
   all `false`; after the switch, stop the old backend, **then** turn them on in the new ones (step 17).
2. **Draft files are local today.** `_drafts/` resolves under `STORAGE_DRAFT_LOCAL_PATH`, default `./uploads-draft`, which in the
   production container is **not** on the Synology. Find them (step 3) and copy them to the new `Drafts` folder, or users lose drafts at the switch.
3. **The DHM webhook cannot use the new web path.** The ALB sends everything to the frontend, and the frontend forwards only
   `/api/backend/*`. `POST /api/v1/integration/dhm/webhook` must therefore keep a direct path to a backend until the API Gateway
   exists (decision D11). Keep that location in the host nginx vhost, pointing at a new backend by its private IP (step 13), and allow the
   host nginx server's address on the backend port. See [API-ROUTES.md](API-ROUTES.md).

## Preparation, days before (no user impact)

1. [ ] Release the HA code through the normal route (SIT, staging, main) with the production-readiness checks. Every HA setting defaults to today's behaviour, so production keeps running untouched.
2. [ ] Infra: production RDS whitelist for the Zone B backend; `sg-alb-local` Allow rules for the production frontends' IPs and the Deny for the internal port; one security group per role (frontend, backend) instead of the shared KPN-EUP; an HTTPS listener with the certificate for the public hostname; Cloudflare DNS-only or proxied decision (D10) made; the production listener rule for the real hostname.
3. [ ] **Find where production files live today.**
   ```bash
   # ECS-DB, Zone A
   docker inspect $(docker ps --format '{{.Names}}' | grep -i eos | grep -i back | head -1) --format '{{range .Mounts}}{{.Source}} -> {{.Destination}}{{"\n"}}{{end}}'
   docker exec <backend-container> sh -c 'ls /mnt/synology/EXIM/Import | head; find /mnt/synology/EXIM/Import -type f | wc -l; ls /app/uploads-draft 2>/dev/null | head; find /app/uploads-draft -type f 2>/dev/null | wc -l'
   ```
   PM's production uploads were a broken link in September 2026: check before assuming the Synology folder is current.
4. [ ] Production Synology folder: `APPs/EXIM` with `Import` and `Drafts`, mounted at the same path on **both** production backends (DEPLOY-STEPS.md step 5 with `//172.30.1.94/APPs/EXIM`), plus the marker `.eos-mount` in both folders. Copy existing files with `cp -rn <old>/. <new>/` and repeat the copy until the switch (`-n` never overwrites; names carry a unique id, so repeats are safe). Do not mount the production share on any test server.
5. [ ] The Zone B test servers become production Zone B: stop the pilot containers (`./cleanup.sh`), and make sure no cloned production container, host cron line or `fstab` mount is left (DEPLOY-STEPS.md step 4).
6. [ ] Partners: ask Syncera, Coupa and DHM to allow **both zones'** NAT addresses (decision D7), and tell the DHM owner nothing changes for the webhook URL yet.
7. [ ] If DNS is part of the switch: lower the hostname's TTL to 60 s one day before.
8. [ ] A production release script (the pilot scripts refuse a production database on purpose). Until it exists, use the compose files directly as in their headers, one server at a time, with the migration as a one-off step first:
   ```bash
   docker compose -f docker-compose.ha.backend.yml --env-file /opt/eos/compose.env run --rm --no-deps \
     -e RUN_MIGRATIONS_ON_START=true --entrypoint npm backend run migrate:prod
   ```

## Build beside production (no user impact)

9. [ ] On **both** production backends start the new backend container on a new port next to the old one (settings in `/opt/eos/`, outside the checkout, `chmod 600`):
   - `DATABASE_URL` production, `DATABASE_SSL=true` with the CA file; `PG_POOL_MAX=10` (two nodes = 20, plus the old backend's pool during the overlap: check `SHOW max_connections`)
   - `STORAGE_HOST_MOUNT` and `DRAFT_HOST_MOUNT` the production folders, `STORAGE_REQUIRE_MOUNT=true`, `STORAGE_REQUIRE_NETWORK_FS=true`
   - SSO on: `OIDC_DISCOVERY_URL`, `OIDC_CLIENT_ID`, `OIDC_REDIRECT_URI` on the **real hostname** (the Hub redirect stays valid); real `SMTP_*` relay, not Mailpit
   - the **same `JWT_ACCESS_SECRET` as production today**, so users stay signed in across the switch (sessions are in the database, so they carry over)
   - `FRONTEND_URL` / `CORS_ORIGINS` on the real hostname; `COOKIE_SECURE=true` (HTTPS terminates at the WAF/ALB)
   - `TRUST_PROXY` = the hops in front of the backend: ALB internal listener and the frontend proxy (2), plus the ALB for users and the WAF/Cloudflare when used. Verify by logging the client address seen for a request from a known address; do not guess
   - the four job flags **false** (hazard 1)
   - `BIND_ADDR` the server's own private IP; `EOS_SUBNET` the registered `/24`
10. [ ] On both production frontends start the new frontend container on a new port, `BACKEND_INTERNAL_URLS=http://172.28.92.68:<listener port>,http://172.28.103.207:<listener port>`.
11. [ ] ALB: server groups `eos-prod-web` and `eos-prod-api`, an internal listener port for EOS, and a rule for the real hostname (INFRA-REQUEST.md settings, with production IPs).
12. [ ] Testers map the real hostname to the ALB in their hosts file and run SSO sign-in, an upload, a download, and T2, T3, T4, T6, T7 and T10 (TEST-STEPS.md). Real users still use the old path.
    Check the old and new paths read the **same** data (same shipment visible on both) and that an upload on one is downloadable on the other.
13. [ ] Find today's entry point and prepare the new vhost text (do not reload yet):
    ```bash
    # ECS-App 172.28.80.50, and on a laptop: curl -sI https://<hostname>
    sudo nginx -T 2>/dev/null | grep -nE 'server_name|proxy_pass|listen|location' | head -40
    ```
    The prepared change: the `location /` proxy_pass moves from the old frontend to the ALB listener rule address; a separate
    `location = /api/v1/integration/dhm/webhook` (raw body, no buffering change, same headers) points at a new backend's private
    address and port (hazard 3).

## The switch (about 5 minutes)

14. [ ] Copy files one last time: `cp -rn <old Import>/. <production Import>/.` and the same for drafts.
15. [ ] At the host nginx vhost apply the prepared change, then `sudo nginx -t && sudo nginx -s reload`. New requests take the new path at once; requests in flight finish on the old one.
16. [ ] Check: 40-request loop through the real hostname, an SSO sign-in, an upload and a download, a webhook delivery from DHM (or a signed test request), the logs of both new backends for 15 minutes, then the file copy again.
17. [ ] **Job handover** (hazard 1), once step 16 is clean: stop the old backend (`docker update --restart=no <name> && docker stop <name>`), then restart the new backends **one at a time** with the job flags `true`. Watch that each job runs once (DB lock) and that each e-mail goes out once.
18. [ ] Rollback at any point before step 17: restore the old `proxy_pass` and reload again. The old containers are untouched and both paths use the same database. After step 17 rollback also needs the old backend started and the new jobs switched off again.
19. [ ] Later, point DNS straight at the WAF or ALB. The old path keeps answering during the TTL, so that step has no downtime either.

Done when step 16 passes and the old path has had no traffic for 24 hours (its access log).

## Gate (guideline path, step 6)

Stop one frontend and one backend: the app still works; files are visible from both nodes; jobs ran once (`run-checks.sh outage fe|be`, `files`).

## Clean-up after cutover (phase 11)

After 24 hours with no traffic on the old path:
- [ ] Stop the old production containers and keep them from restarting: `docker update --restart=no <name> && docker stop <name>`.
- [ ] Close the old ports (backend 3003, frontend 3020) in the security group.

After two weeks without a rollback:
- [ ] Remove the old containers and images, `docker-compose.production.*.yml` usage, host cron lines and hard-coded IPs.
- [ ] Remove the host nginx vhost once DNS points at the WAF or ALB and a gateway route carries the DHM webhook (D11).
- [ ] Remove the old local `uploads-draft` copy once drafts are confirmed on the share.

Test leftovers: see the end of [../deploy/zone-b-pilot/DEPLOY-STEPS.md](../deploy/zone-b-pilot/DEPLOY-STEPS.md). Update the port and subnet register.

## Open before this can run

- Decisions D3 (production internal name for the backends), D8 (one ALB or two), D9/D10 (CNAME, Cloudflare mode), D11 (API Gateway) from the guideline.
- A production release script, and a `TRUST_PROXY` hop count measured on the real path.
- Whether the production DHM webhook arrives through the host nginx today (confirm in step 13); if it arrives another way, adjust hazard 3.
