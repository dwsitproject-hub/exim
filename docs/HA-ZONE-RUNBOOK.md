# Deploy steps: Zone B and Zone A Test

Run every command on the server named in the step title (PuTTY). Do Zone B first, then Zone A Test, so the first node proves
the recipe. Nothing here touches production. Scripts: [deploy/zone-b-pilot/](../deploy/zone-b-pilot/README.md). Production comes
later: [HA-PRODUCTION-CUTOVER.md](HA-PRODUCTION-CUTOVER.md).

| Label | IP | Role |
|---|---|---|
| BE-B | 172.28.96.51 | backend (also runs the shared mail catcher, Mailpit) |
| FE-B | 172.28.96.50 | frontend |
| BE-A | 172.28.85.51 | backend |
| FE-A | 172.28.85.50 | frontend |

Start every session with `hostname -I` to be sure you are on the server you mean.

## Database: the current staging database (no new database)

This runbook uses the **existing staging database** (`eos_staging`), so there is no `copy-db.sh` step and no `eos_pilot` database.
Put the staging `DATABASE_URL` in `backend.env`. Consequences:

- The pilot **shares data with the staging app**. Tester writes (shipments, uploads) land in staging data: use test records only.
- The pilot keeps every outward job **off** (PO polling, DHM sync, Coupa, ETA reminders), SSO **off** and mail going to **Mailpit**.
  `preflight.sh` refuses to continue otherwise, so the pilot and the old staging app never both call a partner or send mail.
  Keep the old staging app running as it is.
- Use a **new `JWT_ACCESS_SECRET`** for the pilot (same on both backends). Pilot sign-ins do not mix with staging sign-ins.
- `release.sh be` runs the migrations against staging. They are additive (new table `job_last_run`, `CREATE ... IF NOT EXISTS`),
  so the old staging app keeps working, but a rollback does not undo them.
- Take a backup first: `pg_dump -Fc` of the staging database, kept until the test ends.
- Staging RDS connection budget: two backends add 20 connections (`PG_POOL_MAX=10` each); `preflight.sh be` checks it.
- `cleanup.sh` never drops the staging database. It also does not remove the tester user: delete it yourself at the end (step 11).

## 0. Before you start (Infra / you)

1. Register with Infra (proposed values, change them in the steps if a port or subnet is taken):
   backend port `13201`, frontend port `8202`, ALB internal listener port `13500`, Docker subnets `192.168.253.0/24` (backends) and
   `192.168.254.0/24` (frontends). The subnets must be outside `172.16.0.0/12` and the office ranges.
2. Staging RDS (ApsaraDB): whitelist BE-A and BE-B (172.28.85.51, 172.28.96.51). Get the ApsaraDB CA file.
3. Security groups: ALB to FE `8202`; ALB to BE `13201`; FE-A and FE-B to the ALB internal listener `13500`; TCP `1025` on BE-B from
   BE-A (172.28.85.51) only (test mail). Until the ALB exists, also FE to BE `13201` directly.
4. Synology (skip for a first run and set `STORAGE_REQUIRE_MOUNT=false`; shared-file behaviour is then not proven): folder
   `APPs/dev/EOS-PILOT` with subfolders `Import` and `Drafts`, an SMB account, SMB reachable from both backend IPs.
5. Take the `pg_dump -Fc` backup of the staging database.

## 1. All four servers: clean and clone

```bash
hostname -I
docker ps -a            # nothing from another zone or app may be copied here
crontab -l              # must be empty
sudo mkdir -p /opt/EOS /opt/eos-pilot/certs
sudo chown -R $USER /opt/EOS /opt/eos-pilot && chmod 700 /opt/eos-pilot
git clone <repo-url> /opt/EOS
cd /opt/EOS && git checkout feat/ha-zone-b
```

The servers must start empty (not cloned from Zone A). If `docker ps -a`, `crontab -l` or `/etc/fstab` show production items, stop
and ask Infra.

## 2. BE-B (172.28.96.51): settings

```bash
cd /opt/EOS/deploy/zone-b-pilot
cp examples/compose.env.example /opt/eos-pilot/compose.env
cp examples/backend.env.example /opt/eos-pilot/backend.env
chmod 600 /opt/eos-pilot/*.env
cp <ApsaraDB CA file> /opt/eos-pilot/certs/apsaradb-ca.pem
nano /opt/eos-pilot/compose.env
nano /opt/eos-pilot/backend.env
```

In `compose.env` set:

```
EOS_SUBNET=192.168.253.0/24
BIND_ADDR=172.28.96.51
BACKEND_PORT=13201
PILOT_TWO=false
MAILPIT_SMTP_BIND=172.28.96.51
CORS_ORIGINS=http://172.28.96.50:8202
DATABASE_SSL=true
STORAGE_HOST_MOUNT=/mnt/eos-pilot-nas/Import
DRAFT_HOST_MOUNT=/mnt/eos-pilot-nas/Drafts
```

`preflight.sh` fails on any value still written as `<...>`, so also give the settings this server does not use a real value:
`EOS_SUBNET_FE=192.168.254.0/24` and `FRONTEND_PORT=8202`.

Leave `TRUST_PROXY=2`, `COOKIE_SECURE=false` (plain HTTP until the WAF), `PG_POOL_MAX=10`, `STORAGE_REQUIRE_MOUNT=true`.
Without the Synology: `STORAGE_REQUIRE_MOUNT=false`, and any local folders whose names contain `pilot`.

In `backend.env` set:

- `DATABASE_URL` the staging URL (password percent-encoded, `?sslmode=require`): `postgres://<user>:<encoded>@pgm-d9jx9o06qae8gf3h.pgsql.ap-southeast-5.rds.aliyuncs.com:5432/eos_staging?sslmode=require`
- `JWT_ACCESS_SECRET` a new value: `openssl rand -base64 48`
- keep `PO_POLLING_ENABLED`, `DHM_ENABLED`, `COUPA_STAGING_INTEGRATION_ENABLED`, `ETA_REMINDER_ENABLED` = `false`, `OIDC_*` empty,
  `SMTP_HOST=mailpit`, `SMTP_PORT=1025`

There are three settings files per server in `/opt/eos-pilot/` (`compose.env`, `backend.env`, `frontend.env`). Never copy them
between servers: the IP, `SMTP_HOST` and secrets differ.

## 3. BE-A (172.28.85.51): settings

Same as step 2, with these differences:

- `compose.env`: `BIND_ADDR=172.28.85.51`, `MAILPIT_SMTP_BIND=127.0.0.1` (no Mailpit here)
- `backend.env`: `SMTP_HOST=172.28.96.51` (the shared catcher on BE-B), `SMTP_PORT=1025`
- everything else identical to BE-B: the **same `JWT_ACCESS_SECRET`**, the same `DATABASE_URL`, ports and subnet

## 4. BE-B: shared files, pre-flight, release

Shared files (do on BE-B and BE-A, skip without the Synology):

```bash
sudo mkdir -p /mnt/eos-pilot-nas && sudo chattr +i /mnt/eos-pilot-nas
sudo install -m 600 /dev/null /etc/eos-nas.cred && sudo nano /etc/eos-nas.cred     # username=...  password=...
printf '//172.30.1.94/APPs/dev/EOS-PILOT /mnt/eos-pilot-nas cifs credentials=/etc/eos-nas.cred,uid=0,gid=0,file_mode=0660,dir_mode=0770,vers=3.0,iocharset=utf8,noserverino,_netdev,nofail 0 0\n' | sudo tee -a /etc/fstab
sudo systemctl daemon-reload && sudo mount /mnt/eos-pilot-nas && findmnt /mnt/eos-pilot-nas
sudo mkdir -p /mnt/eos-pilot-nas/Import /mnt/eos-pilot-nas/Drafts
sudo touch /mnt/eos-pilot-nas/Import/.eos-mount /mnt/eos-pilot-nas/Drafts/.eos-mount
```

Once `findmnt` shows the `cifs` mount, add `STORAGE_REQUIRE_NETWORK_FS=true` to `compose.env` (the backend then reports
`"files":"cifs"` and stays out of the ALB if the folder is only local).

Pre-flight and release:

```bash
cd /opt/EOS/deploy/zone-b-pilot
./preflight.sh be                 # fix every FAIL before continuing
./release.sh be
curl -s http://172.28.96.51:13201/api/v1/health/ready
```

`release.sh` builds the image, runs the schema migration once, starts Mailpit (because `SMTP_HOST=mailpit`) and then the backend.
Expect `"status":"ready","database":"connected","storage":"ok"` (and `"files":"cifs"` with the network check on).

## 5. BE-A: pre-flight and release

```bash
cd /opt/EOS/deploy/zone-b-pilot
./preflight.sh be                 # also checks that Mailpit on BE-B answers on 172.28.96.51:1025
./release.sh be
curl -s http://172.28.85.51:13201/api/v1/health/ready
```

## 6. Sign-in

SSO is off in the pilot, so give the testers a local login. On BE-B:

```bash
cd /opt/EOS/deploy/zone-b-pilot
./create-pilot-user.sh tester@energi-up.com        # prints a generated password once; copy it now
```

This adds one admin user to the **staging** database. Delete it in step 11.

## 7. FE-B (172.28.96.50) and FE-A (172.28.85.50): settings and release

```bash
cd /opt/EOS/deploy/zone-b-pilot
cp examples/compose.env.example /opt/eos-pilot/compose.env
cp examples/frontend.env.example /opt/eos-pilot/frontend.env
chmod 600 /opt/eos-pilot/*.env
nano /opt/eos-pilot/compose.env
nano /opt/eos-pilot/frontend.env
```

In `compose.env` set `EOS_SUBNET_FE=192.168.254.0/24`, `FRONTEND_PORT=8202`, and `BIND_ADDR` (FE-B `172.28.96.50`, FE-A
`172.28.85.50`). In `frontend.env`, until the ALB exists, point at the two backends:

```
BACKEND_INTERNAL_URLS=http://172.28.85.51:13201,http://172.28.96.51:13201
```

Replace every other `<...>` value too (on a frontend server `EOS_SUBNET=192.168.253.0/24` and `BACKEND_PORT=13201`, unused here). Then on each frontend:

```bash
./preflight.sh fe
./release.sh fe
curl -sI http://<this-FE-IP>:8202/health | head -1                 # HTTP/1.1 200
curl -s http://<this-FE-IP>:8202/api/backend/health/ready          # {"success":true,...}
```

## 8. ALB (Infra)

Hostname `eos-pilot.kpndomain.com` (testers add a hosts-file line, no DNS record). In ALB-Local:

1. **Server group `eos-pilot-web`**: FE-A and FE-B on `8202`, weight 100. Health check HTTP **HEAD** `/health`, timeout 2 s,
   interval 2 s, healthy 2, unhealthy 2, status `http_2xx`. Draining on, 30 s. Session persistence off.
2. **Rule on HTTP:80**: Domain Name = `eos-pilot.kpndomain.com` forwards to `eos-pilot-web`. Leave the default action alone.
3. **Server group `eos-pilot-api`**: BE-A and BE-B on `13201`, weight 100. Health check HTTP **GET** `/api/v1/health/ready`, the
   same 2 s / 2 s / 2 / 2 and `http_2xx`. Draining on, 30 s.
4. **Internal listener** HTTP `13500` named `eos-pilot-api-internal`, forwards to `eos-pilot-api`. Request timeout 120 s, idle
   timeout 75 s, add X-Forwarded-For.
5. **Security group of the ALB alone** (`sg-alb-local`): Allow TCP `13500` from `172.28.85.50/32` and `172.28.96.50/32` (priority 1),
   **Deny** TCP `13500` from `0.0.0.0/0` (priority 100). Allow rules alone restrict nothing on an ALB. Never put the Deny in the shared KPN-EUP group.
6. Testers' laptops, as administrator: add `172.28.92.68 eos-pilot.kpndomain.com` to `C:\Windows\System32\drivers\etc\hosts`, then `ipconfig /flushdns`.

Then on **both FEs** change `frontend.env` to the ALB internal addresses, add the test hostname to `CORS_ORIGINS` in `compose.env`
(`http://172.28.96.50:8202,http://eos-pilot.kpndomain.com`), and release again:

```
BACKEND_INTERNAL_URLS=http://172.28.92.68:13500,http://172.28.103.207:13500
```

```bash
./release.sh fe
```

Checks (office laptop, git bash or WSL, in the repo's `deploy/zone-b-pilot/`):

```bash
export PILOT_ALB_URL=http://eos-pilot.kpndomain.com
./run-checks.sh spread                                  # 40 of 40
PILOT_CLOSED_TARGETS="172.28.96.51:13201 172.28.85.51:13201 172.28.92.68:13500 172.28.103.207:13500" ./run-checks.sh closed   # none reachable
```

Both ALB server groups must show every server Healthy.

## 9. Tests (run-checks.sh)

On **BE-B** (the first backend server). `PILOT_USER` and `PILOT_PASS` are the tester from step 6:

```bash
cd /opt/EOS/deploy/zone-b-pilot
./run-checks.sh prod before                                    # on every server: T11 baseline
export PILOT_USER=tester@energi-up.com PILOT_PASS='<password>'
HA_NODE1=http://172.28.96.51:13201 HA_NODE2=http://172.28.85.51:13201 ./run-checks.sh app    # T1: 13 of 13
export PILOT_FE_URL=http://172.28.96.50:8202
./run-checks.sh failover                                       # 80 of 80 while one backend stops
./run-checks.sh dbdrop                                         # T6: next request works after the DB sessions are killed
./run-checks.sh files                                          # T7: prints a name; run files-verify <name> on BE-A
./run-checks.sh mail                                           # Mailpit is up
```

Through the ALB, with the sign-in so T9 (users stay signed in) is measured at the same time:

```bash
export PILOT_ALB_URL=http://172.28.92.68 PILOT_ALB_HOST=eos-pilot.kpndomain.com
./run-checks.sh outage fe            # on FE-B: T2, stops the frontend for 30 s while requests run (0 failed)
./run-checks.sh outage be            # on BE-B: T3 (0 failed)
./run-checks.sh outage be 30 1000    # T4: on BE-A and BE-B at the same time (502 while down, 200 right after)
```

T5 (zone outage): at the same time `./run-checks.sh outage fe 30 40` on FE-B and `./run-checks.sh outage be 30 40` on BE-B.
At the end `./run-checks.sh prod after` on every server (T11). Also upload a file in the app and list it on both backends
(`ls -lt /mnt/eos-pilot-nas/Import | head -5`). Results are saved in `/opt/eos-pilot/results/`: send them to the HA lead.

Jobs run once (T8): the jobs are off in the pilot. To prove it, set one flag (for example `ETA_REMINDER_ENABLED=true`) on **both**
backends with Mailpit as the only SMTP, run `./release.sh be` on each, and check that each e-mail appears once in Mailpit and only
one backend's log shows the run. Switch it off again.

## 10. Day to day

- Update, one server at a time: drain it in the ALB first (server group weight 0, wait 30 s), then
  `cd /opt/EOS && git pull && cd deploy/zone-b-pilot && ./release.sh be` (or `fe`), check its health, set the weight back to 100,
  wait until it shows Healthy, then the next server. Backends first, then frontends.
- Roll back: `./release.sh be --rollback` (or `fe`). Migrations are not rolled back; keep schema changes additive.
- Logs: `docker compose -p eos-pilot-be logs -f --tail 100` (or `eos-pilot-fe`).
- After a patch or reboot, before restoring the weight: `findmnt /mnt/eos-pilot-nas`, `ip route get 172.30.1.94`, `docker ps`.
- Never on a shared server: `systemctl restart docker`, edits to `/etc/docker/daemon.json`, `docker system prune`, `netplan apply`.

Common problems:

| Symptom | Cause | Fix |
|---|---|---|
| `curl https://github.com` prints nothing | no SNAT entry for the vSwitch | Infra |
| Container exits with code 255 | `BIND_ADDR` is another server's IP | set this server's IP |
| Backend not ready, "mount missing" | Synology not mounted, or `.eos-mount` missing | `findmnt`, `mount /mnt/eos-pilot-nas` |
| `/api` 502 on one frontend only | the ALB security group has no Allow for that frontend's /32 | add it |
| A laptop reaches the internal port | no Deny rule in `sg-alb-local` | add it |
| Signed out when the other zone answers | different `JWT_ACCESS_SECRET` | same value on both |
| `/ready` shows a database timeout | backend IP not on the RDS whitelist | add it |
| `Cannot read properties of undefined (reading 'searchParams')` | DB password not percent-encoded | encode it |
| `Pool overlaps with other one` | Docker subnet already used on that server | another `/24` from the register |

## 11. Clean up when the pilot ends

On each server (`be` on the backends, `fe` on the frontends):

```bash
cd /opt/EOS/deploy/zone-b-pilot
./cleanup.sh be            # type eos_staging to confirm; removes containers, images, dumps; the staging database stays
./cleanup.sh be --remove-settings     # after the write-up is sent
```

Also: delete the tester user from the staging database (`DELETE FROM users WHERE email='tester@energi-up.com'` after its
`refresh_tokens`), delete `APPs/dev/EOS-PILOT` and the `fstab` line and `/etc/eos-nas.cred` on both backends, remove the test
hostname rule, server groups, internal listener and the two security group rules from ALB-Local, remove the testers' hosts-file
lines, remove the backend IPs from the RDS whitelist, and update Infra's register. Delete the backup dump when the test ends.

## 12. Production later

Same repo and images. Follow [HA-PRODUCTION-CUTOVER.md](HA-PRODUCTION-CUTOVER.md): production database and Synology folder,
`JWT_ACCESS_SECRET` reused from today so users stay signed in, SSO and real mail on, the four job flags switched on **after** the
old backend is stopped, and `TRUST_PROXY` set to the hops on the real path.
