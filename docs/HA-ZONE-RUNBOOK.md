# EOS: two-zone test runbook (Zone A Test + Zone B)

EOS version of guideline v4 phases 1 to 9. It builds the target layout on the test servers, proves it through ALB-Local, and
leaves production untouched. The scripts and their flags are in [deploy/zone-b-pilot/README.md](../deploy/zone-b-pilot/README.md);
this page is the order of work, who does what, and the EOS values. Production comes later: [HA-PRODUCTION-CUTOVER.md](HA-PRODUCTION-CUTOVER.md).

Do not start a phase before the previous one passes its check. Run every command on the server named above its block; start each
session with `hostname -I` (prompts look alike, and a run on the wrong server was PM's most common slip).

## Target layout

| Node | Private IP | Runs | Port |
|------|-----------|------|------|
| FE Zone A Test | 172.28.85.50 | EOS frontend container | `<FE port>` |
| FE Zone B | 172.28.96.50 | same frontend image | `<FE port>` |
| BE Zone A Test | 172.28.85.51 | one backend container | `<BE port>` |
| BE Zone B | 172.28.96.51 | one backend container, plus the shared Mailpit | `<BE port>`; SMTP 1025 |
| ALB-Local | 172.28.92.68 (A), 172.28.103.207 (B) | HTTP:80 rule for `eos-pilot.kpndomain.com` to both frontends; internal HTTP `<listener port>` (frontends only) to both backends | 80, `<listener port>` |

Request path: browser, ALB-Local :80, frontend A or B, `/api/backend` proxy to ALB-Local `<listener port>`, backend A or B, then
ApsaraDB (staging), Synology, SMTP (Mailpit). Losing any one server, or a whole zone, leaves the app up.

Ports and the Docker `/24` come from Infra's register (free on each server). Production today uses backend 3003 and frontend 3020;
the pilot must use different ones.

## Phase 1: Infra prerequisites (Infra, Network)

- [ ] Servers from a **clean image** (Ubuntu, Docker, Compose v2, git, cifs-utils). Not clones of production.
- [ ] SNAT entry for each vSwitch (172.28.80.0/20 and 172.28.96.0/20) and route table `vtb-k1aud9ikcs1qclmxrigna`.
- [ ] Office route for the whole vSwitch ranges, not single addresses.
- [ ] Security group rules, one per line with "EOS" in the description:
  - FE port from 172.28.80.0/20 and 172.28.96.0/20 (the ALB reaches the frontends)
  - BE port from 172.28.80.0/20 and 172.28.96.0/20 (the ALB internal listener reaches the backends)
  - TCP 1025 on BE Zone B from 172.28.85.51/32 only (Zone A Test sends test mail to the catcher)
- [ ] RDS whitelist: both backend IPs on the **staging** RDS. BE Zone B on the production RDS only if you copy production (see Phase 4).
- [ ] Synology: folder `APPs/dev/EOS-PILOT` with subfolders `Import` and `Drafts`, an SMB account, SMB reachable from both backend IPs.
- [ ] Port and subnet register: FE port, BE port, listener port, and a Docker `/24` outside 172.16.0.0/12 and the office ranges, for the backend and frontend servers.
- [ ] Test hostname `eos-pilot.kpndomain.com` (no DNS needed: hosts-file line).

Done when `curl -sS -m 10 -o /dev/null -w "%{http_code}\n" https://github.com` prints 200 on every server.

## Phase 2: Prepare every server (App team, all four servers)

```bash
hostname -I
docker ps -a ; crontab -l ; systemctl is-active nginx ; grep -E 'cifs|nfs' /etc/fstab ; ip route get 172.30.1.94
sudo git clone <repo-url> /opt/EOS && cd /opt/EOS && git checkout feat/ha-zone-b
sudo mkdir -p /opt/eos-pilot/certs && sudo chown -R "$USER" /opt/eos-pilot && chmod 700 /opt/eos-pilot
cp deploy/zone-b-pilot/examples/compose.env.example /opt/eos-pilot/compose.env
```

On a clean server everything in the first line is empty. On a clone, get Infra's agreement first, then for each container that is
not yours `docker update --restart=no <name> && docker stop <name>`, `systemctl disable --now nginx`, comment out copied cron
lines and copied network mounts in `/etc/fstab`, and `docker network rm` the cloned networks. Static routes kept from an old
subnet are fixed as in the guideline (phase 2, step 2). The preflight (`./preflight.sh be|fe`) checks all of this.

Done when `./preflight.sh` shows no FAIL on any of the four servers.

## Phase 3: Shared files on the Synology (App team, Synology admin; both backends)

The pilot uses its own folder, never `APPs/EXIM` or any production path.

```bash
# BE Zone B and BE Zone A Test, the same path on both
sudo mkdir -p /mnt/eos-pilot-nas && sudo chattr +i /mnt/eos-pilot-nas
sudo install -m 600 /dev/null /etc/eos-nas.cred && sudo nano /etc/eos-nas.cred      # username=, password=
grep -q eos-pilot-nas /etc/fstab || printf '//172.30.1.94/APPs/dev/EOS-PILOT /mnt/eos-pilot-nas cifs credentials=/etc/eos-nas.cred,uid=0,gid=0,file_mode=0660,dir_mode=0770,vers=3.0,iocharset=utf8,noserverino,_netdev,nofail 0 0\n' | sudo tee -a /etc/fstab
sudo systemctl daemon-reload && sudo mount /mnt/eos-pilot-nas && findmnt /mnt/eos-pilot-nas
sudo mkdir -p /mnt/eos-pilot-nas/Import /mnt/eos-pilot-nas/Drafts
sudo touch /mnt/eos-pilot-nas/Import/.eos-mount /mnt/eos-pilot-nas/Drafts/.eos-mount
```

`uid=0,gid=0` because the EOS containers run as root. `chattr +i` stops anything writing to local disk while the share is not
mounted. `nofail` keeps the server booting when the Synology is down.

In `/opt/eos-pilot/compose.env` on both backends:

```
STORAGE_HOST_MOUNT=/mnt/eos-pilot-nas/Import
DRAFT_HOST_MOUNT=/mnt/eos-pilot-nas/Drafts
STORAGE_REQUIRE_MOUNT=true
STORAGE_REQUIRE_NETWORK_FS=true      # ready then fails unless both folders are really cifs, and reports "files":"cifs"
```

Done when `findmnt` shows the `//172.30.1.94/APPs/dev/EOS-PILOT` cifs mount on both backends and
`touch /mnt/eos-pilot-nas/Import/from-a` on one is listed on the other (`./run-checks.sh files` does this).

## Phase 4: Test database (App team)

Pick one:

- **Own copy (guideline default).** DBA creates `eos_pilot` on the **staging** RDS; on BE Zone B run
  `SRC_DATABASE_URL='postgres://<readonly>:...@<prod-rds>:5432/<db>?sslmode=require' ./copy-db.sh`. It restores a production dump,
  empties sessions and e-mailed links, and prints row counts against production. Delete the dump when the test ends.
  Because the copy holds real attachment names, never point the pilot at the production Import folder (preflight enforces a pilot folder).
- **Existing staging database (`eos_staging`).** Skip the copy; set `DATABASE_URL` to it. See "Using the staging database" in the
  pilot README for what that changes (shared data, migration `097_job_last_run` runs on staging, never dropped by cleanup).

Percent-encode the password in the URL (`encodeURIComponent`); preflight checks it. Sign-in for testers is local, because the Hub is
off: `./create-pilot-user.sh tester@energi-up.com`.

Done when row counts match (own copy) and `refresh_tokens`, `email_verification_tokens` and `password_reset_tokens` are empty.

## Phase 5: Backends (App team)

On BE Zone B first, then BE Zone A Test. Settings in `/opt/eos-pilot`, outside the checkout:

| File | Setting | Value |
|------|---------|-------|
| `compose.env` | `EOS_SUBNET` | the registered `/24` (outside 172.16.0.0/12) |
| `compose.env` | `BIND_ADDR` | **this server's own** private IP (172.28.96.51 or 172.28.85.51) |
| `compose.env` | `BACKEND_PORT`, `PILOT_TWO` | the registered port, `false` (one backend per server) |
| `compose.env` | `MAILPIT_SMTP_BIND` | BE Zone B: 172.28.96.51. BE Zone A Test: `127.0.0.1` (no Mailpit there) |
| `compose.env` | `TRUST_PROXY`, `PG_POOL_MAX` | `2` (frontend, ALB internal listener), `10` (two backends = 20 connections) |
| `compose.env` | `COOKIE_SECURE`, `CORS_ORIGINS` | `false` on plain HTTP; `http://eos-pilot.kpndomain.com` |
| `backend.env` | `DATABASE_URL`, `DATABASE_SSL`, CA file | staging URL, `true`, `/opt/eos-pilot/certs/apsaradb-ca.pem` |
| `backend.env` | `JWT_ACCESS_SECRET` | `openssl rand -base64 48`, **identical on both backends** (else a sign-in on one zone is rejected by the other) |
| `backend.env` | `PO_POLLING_ENABLED`, `DHM_ENABLED`, `COUPA_STAGING_INTEGRATION_ENABLED`, `ETA_REMINDER_ENABLED` | all `false` |
| `backend.env` | `OIDC_DISCOVERY_URL`, `OIDC_CLIENT_ID`, `OIDC_REDIRECT_URI` | empty (the Hub knows only production redirects) |
| `backend.env` | `SMTP_HOST`, `SMTP_PORT` | BE Zone B: `mailpit`, `1025`. BE Zone A Test: `172.28.96.51`, `1025` |

Never copy `compose.env` or `backend.env` between servers or from Zone A: `BIND_ADDR`, `SMTP_HOST` and secrets differ.

```bash
cd /opt/EOS/deploy/zone-b-pilot
./preflight.sh be
./release.sh be            # migrations once, then the backend; on BE Zone A Test the migration is a no-op
curl -s http://<BIND_ADDR>:<BE port>/api/v1/health/ready
```

Expected: `"status":"ready","database":"connected","storage":"ok","files":"cifs"`. Done when both backends answer that and
`docker ps` shows exactly one healthy backend container on each.

## Phase 6: Frontends (App team)

`/opt/eos-pilot/compose.env`: `BIND_ADDR` (this server's IP), `FRONTEND_PORT`, `EOS_SUBNET_FE`.
`/opt/eos-pilot/frontend.env`:

```
BACKEND_INTERNAL_URLS=http://172.28.92.68:<listener port>,http://172.28.103.207:<listener port>
```

Before Phase 7 exists, check a frontend against the backends directly
(`http://172.28.85.51:<BE port>,http://172.28.96.51:<BE port>`), then switch to the ALB addresses. An address that fails twice is
skipped for 10 s; a failed GET goes to the other address, a POST is re-sent only if nothing reached a backend.

```bash
./preflight.sh fe && ./release.sh fe
curl -s -o /dev/null -w "%{http_code}\n" http://<BIND_ADDR>:<FE port>/health        # 200
curl -s http://<BIND_ADDR>:<FE port>/api/backend/health/ready                         # {"success":true,...}
```

Done when both frontends answer `/health` with 200 and `/api/backend/health/ready` with `ready`.

## Phase 7: ALB (Infra, or the app team with console access)

Server Load Balancer, ALB, ALB-Local. Exact settings PM tested:

1. **Server group `eos-pilot-web`**: FE Zone A Test and FE Zone B on the FE port, weight 100. Health check HTTP, method **HEAD**, path
   `/health`, timeout 2 s, interval 2 s, healthy 2, unhealthy 2, status `http_2xx`. Draining on, 30 s. Session persistence off.
2. **Rule on HTTP:80** (listener `lsn-qjvgvut3wv5virxbh1`): Domain Name = `eos-pilot.kpndomain.com`, forward to `eos-pilot-web`. Leave the default action alone.
3. **Server group `eos-pilot-api`**: BE Zone A Test and BE Zone B on the BE port, weight 100. Health check HTTP **GET**
   `/api/v1/health/ready`, same 2 s / 2 s / 2 / 2 and `http_2xx`. Draining on, 30 s.
4. **Internal listener**: HTTP, a port reserved for EOS in the register (`<listener port>`), name `eos-pilot-api-internal`, forward to
   `eos-pilot-api`. Request timeout 120 s, idle timeout 75 s, add X-Forwarded-For. EOS's own proxy uses Node's fetch, whose idle sockets close after about 4 s by default (verify on the real frontend; it must stay well below 75 s), so 75 s is safe.
5. **Security group for the ALB alone** (`sg-alb-local`): Allow TCP `<listener port>` from 172.28.85.50/32 and 172.28.96.50/32, priority 1;
   **Deny** TCP `<listener port>` from 0.0.0.0/0, priority 100. Allow rules alone restrict nothing on an ALB. Never put that Deny in the shared KPN-EUP group.
6. **Testers' laptops**: as administrator add `172.28.92.68 eos-pilot.kpndomain.com` to `C:\Windows\System32\drivers\etc\hosts`, then `ipconfig /flushdns`.

Checks (run from an office laptop unless noted):

| Check | Command | Pass |
|-------|---------|------|
| Groups healthy | ALB console | every server Healthy |
| Through the ALB | `PILOT_ALB_URL=http://eos-pilot.kpndomain.com ./run-checks.sh spread` | 40 of 40 |
| Zone B address | `PILOT_ALB_ZONEB_URL=http://172.28.103.207 PILOT_ALB_HOST=eos-pilot.kpndomain.com` with `spread` | 10 of 10 |
| Internal listener closed to users | `PILOT_CLOSED_TARGETS="... 172.28.92.68:<listener port>" ./run-checks.sh closed` | not reachable |
| Internal listener open to frontends | on each FE: `curl -s -o /dev/null -w "%{http_code}\n" http://172.28.92.68:<listener port>/api/v1/health/ready` | 200 |

## Phase 8: Tests T1 to T11 (App team, office laptop and servers)

Run every test through the ALB with the request loop going. Commands, and where each runs, are in the pilot README ("Preflight,
cross-zone proof and the guideline's tests"). Order:

1. `./run-checks.sh prod before` on every server (T11 baseline).
2. T1 on BE Zone B: `HA_NODE1=http://172.28.96.51:<BE port> HA_NODE2=http://172.28.85.51:<BE port> PILOT_USER=... PILOT_PASS=... ./run-checks.sh app` (13 of 13).
3. T2 (`outage fe` on a frontend), T3 (`outage be` on a backend), T4 and T5 (two servers at once), with `PILOT_USER`/`PILOT_PASS` set so T9 (signed in) is measured at the same time.
4. T6 `./run-checks.sh dbdrop`; T7 `./run-checks.sh files` then upload a file in the app and list it on both backends.
5. T8 jobs: they are off in the pilot. To prove "once": switch **one** job on in both `backend.env` (for example `ETA_REMINDER_ENABLED=true`, with Mailpit as the only SMTP), restart, and check that each reminder e-mail appears once in Mailpit and only one backend log shows the run. Switch it off again.
6. T10 from the laptop, T11 `./run-checks.sh prod after` on every server.

Done when T1 to T11 pass and the write-up (results, findings, owner per finding) is with the HA lead. Save each run's output from
`/opt/eos-pilot/results/`.

## Phase 9: Day to day

Every deploy, rollback, patch or reboot is done one server at a time, **with that server drained in the ALB first**.

1. ALB console, the server group (`eos-pilot-api` for a backend, `eos-pilot-web` for a frontend): set that server's weight to 0, wait 30 s.
2. On the server: `cd /opt/EOS/deploy/zone-b-pilot && git -C /opt/EOS pull && ./release.sh be` (or `fe`). Backends first, then frontends (schema changes are additive).
3. Check `curl -s http://<BIND_ADDR>:<port>/api/v1/health/ready` (backend) or `/health` (frontend).
4. Weight back to 100, wait until the group shows Healthy, then the next server.

Rollback (same drain first): `./release.sh be --rollback`. Migrations are not rolled back; keep schema changes additive.

After an OS patch or reboot, before setting the weight to 100: `findmnt /mnt/eos-pilot-nas`, `ip route get 172.30.1.94`, `docker ps`.

Never on a shared server: `systemctl restart docker`, edits to `/etc/docker/daemon.json`, `docker system prune`, `netplan apply`, or
touching another app's container, network, volume or mount.

### Troubleshooting (from the PM pilot, same causes apply)

| Symptom | Cause | Fix |
|---------|-------|-----|
| `curl https://github.com` prints nothing | no SNAT entry for the vSwitch | Phase 1 |
| Frontend container exits with code 255 | `BIND_ADDR` is another server's IP | set this server's IP |
| Backend not ready, log says mount missing | Synology not mounted, or marker missing | `findmnt`, `mount /mnt/eos-pilot-nas`, `.eos-mount` in both folders |
| `/ready` 503 with a non-network share | `STORAGE_REQUIRE_NETWORK_FS=true` on a local folder | mount the share |
| `/api` 502 on one frontend only | ALB security group has no Allow for that frontend's /32 | add it |
| A laptop reaches the internal port | no Deny rule in `sg-alb-local` | add it |
| A stopped frontend causes about 15 s of failures | health check 3 s / 3 | 2 s / 2 |
| Signed out when the other zone answers | different `JWT_ACCESS_SECRET` | same value on both |
| `/ready` shows a database timeout | backend IP not on the RDS whitelist | add it |
| `Cannot read properties of undefined (reading 'searchParams')` | DB password not percent-encoded | encode it |
| Another app answers the hostname | no listener rule, default group answers | Phase 7 step 2 |
| `Pool overlaps with other one on this address space` | Docker `/24` already used on that server | another `/24` from the register |

## Phase 11 (test leftovers): clean-up

- [ ] `./cleanup.sh be` and `./cleanup.sh fe` (drops `eos_pilot`, never `eos_staging`; removes containers, images, dumps); then `--remove-settings` after the write-up is sent.
- [ ] If the pilot used `eos_staging`: delete the tester user created by `create-pilot-user.sh`.
- [ ] Delete `APPs/dev/EOS-PILOT`, remove its `fstab` line and `/etc/eos-nas.cred` on both backends.
- [ ] Remove the test hostname rule and the test server groups and listener from ALB-Local, the testers' hosts-file lines, and the two Allow/Deny rules in `sg-alb-local`.
- [ ] Remove the test backend IPs from the RDS whitelists.
- [ ] Update the register (ports, subnets, server roles).
