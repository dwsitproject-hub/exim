# Deploy steps: two frontends + two backends across Zone A Test and Zone B (EOS)

Same structure as the Overtime runbook, with EOS's values and scripts. Related documents:

- [INFRA-REQUEST.md](INFRA-REQUEST.md): what to ask Infra for (send it first).
- [TEST-STEPS.md](TEST-STEPS.md): how to test, with what to run and where.
- [PILOT-RESULTS.md](PILOT-RESULTS.md): the results write-up template.
- [README.md](README.md): what each script does and its flags. Production later: [../../docs/HA-PRODUCTION-CUTOVER.md](../../docs/HA-PRODUCTION-CUTOVER.md).

Run every server command on the server named in the step title (PuTTY / SSH). Do Zone B first, then Zone A Test.
Commands for your PC are marked **(PC, PowerShell)**. Start each session with `hostname -I` to be sure you are on the server you mean.

## 0. Values for this application

| Item | EOS |
|---|---|
| App name / folders | `eos`, checkout `/opt/exim` (the folder is named exim, not EOS), settings `/opt/eos-pilot` (three files: `compose.env`, `backend.env`, `frontend.env`) |
| Branch | `feat/ha-zone-b` |
| BE Zone B / BE Zone A Test | 172.28.96.51 / 172.28.85.51 |
| FE Zone B / FE Zone A Test | 172.28.96.50 / 172.28.85.50 |
| Backend port | 13201 |
| Frontend port | 8202 |
| ALB internal listener port | 13600 (to be assigned by Infra) |
| ALB internal listener zone addresses | 172.28.92.68 and 172.28.103.207 |
| Docker subnets (BE / FE) | 192.168.253.0/24 / 192.168.254.0/24 |
| Test host name | eos-pilot.kpndomain.com |
| Health paths | FE `HEAD /health`, BE `GET /api/v1/health/ready` |
| Containers | `eos-pilot-be-backend-1`, `eos-pilot-be-mailpit-1` (BE-B only), `eos-pilot-fe-frontend-1` |

The ports and subnets are our proposals until Infra confirms them. If one changes, change it in step 3 and in INFRA-REQUEST.md.

| Label | Server |
|---|---|
| BE-B | 172.28.96.51 |
| BE-A | 172.28.85.51 |
| FE-B | 172.28.96.50 |
| FE-A | 172.28.85.50 |

## 1. Before you start

1. **Send [INFRA-REQUEST.md](INFRA-REQUEST.md)** and wait for the ALB items (server groups, listener port, host rule, security groups).
   You can deploy the servers while you wait. The ALB switch is step 8.
2. **Decide the database.** This runbook uses the **existing staging database** (`eos_staging`): no copy, no `eos_pilot` database, so
   there is no `copy-db.sh` step. Consequences:
   - The pilot **shares data with the staging app**. Tester writes (shipments, uploads) land in staging data: use test records only.
   - **Difference from Overtime:** the pilot does *not* replace the old staging app. The EOS pilot keeps every outward job **off**
     (PO polling, DHM sync, Coupa, ETA reminders), SSO **off** and mail going to **Mailpit**, and `preflight.sh` refuses to continue
     otherwise. The old EOS backend has no job locks, so leave the old staging app running as it is and never switch the pilot's jobs
     on while it runs. Taking over staging's jobs is part of the production cutover, not of this pilot.
   - Settings stored in the database stay as staging has them. The pilot never writes them.
   - The migration runs against staging. It only adds one table (`job_last_run`, `CREATE ... IF NOT EXISTS`), so the old app keeps
     working if you go back, but rollback does not remove it.
   - Take a `pg_dump -Fc` backup first.
3. **Collect** from the old staging backend's environment file: the staging `DATABASE_URL` (user, password, host, database name). Get the
   A new `JWT_ACCESS_SECRET` is generated for the pilot (pilot sign-ins do not mix with staging's).
4. The staging RDS must whitelist both backend servers, and its `max_connections` must take 20 more (10 per backend).
5. **Files:** the Synology folder `APPs/dev/EOS-PILOT` (INFRA-REQUEST.md item 7). Without it set `STORAGE_REQUIRE_MOUNT=false` in
   step 3; shared-file behaviour is then not proven.

## 2. All four servers: get the code

First time on a server (the folder does not exist):

```bash
sudo mkdir -p /opt/eos-pilot/certs
sudo chown -R $USER /opt/eos-pilot && chmod 700 /opt/eos-pilot
sudo git clone -b feat/ha-zone-b git@github.com:dwsitproject-hub/exim.git /opt/exim
sudo chown -R $USER /opt/exim
```

Folder already exists (a clone of an older server):

```bash
cd /opt/exim
git status --short          # must print nothing
git fetch origin feat/ha-zone-b
git checkout -B feat/ha-zone-b origin/feat/ha-zone-b
git log --oneline -1
```

Later updates: the same `fetch` and `checkout -B`, then `release.sh`. The scripts find the repo from their own location.

## 3. Settings files (in `/opt/eos-pilot/`, outside the checkout)

`preflight.sh` fails on any value still written as `<...>`, so fill every value, including the ones this server does not use.
Never copy these files between servers: the IP, `SMTP_HOST` and ports differ.

### BE-B (172.28.96.51)

```bash
cd /opt/exim/deploy/zone-b-pilot
cp examples/compose.env.example /opt/eos-pilot/compose.env
cp examples/backend.env.example /opt/eos-pilot/backend.env
chmod 600 /opt/eos-pilot/*.env
nano /opt/eos-pilot/compose.env
nano /opt/eos-pilot/backend.env
```

`compose.env`:

| Setting | Value |
|---|---|
| `BIND_ADDR` | this server's own IP (`172.28.96.51`) |
| `BACKEND_PORT` | `13201` |
| `PILOT_TWO` | `false` (one backend per server) |
| `EOS_SUBNET` | `192.168.253.0/24` (a free /24; check `ip route \| grep 192.168.253`) |
| `EOS_SUBNET_FE`, `FRONTEND_PORT` | `192.168.254.0/24`, `8202` (not used on a backend server, but no `<...>` may remain) |
| `MAILPIT_SMTP_BIND` | `172.28.96.51` (BE-B runs the shared mail catcher) |
| `CORS_ORIGINS` | `http://172.28.96.50:8202,http://172.28.85.50:8202` (add the test host name in step 8) |
| `STAGING_DB_NAME` | only if the staging database is not named `eos_staging*` (for example `eos`): its exact name |
| `SHARED_SERVER` | `true` when other apps also run on this server |
| `DATABASE_SSL` | `false` (staging has SSL off, so no CA file is needed) |
| `STORAGE_HOST_MOUNT`, `DRAFT_HOST_MOUNT` | `/mnt/eos-pilot-nas/Import`, `/mnt/eos-pilot-nas/Drafts` (any folder whose name contains `pilot`) |
| `TRUST_PROXY`, `COOKIE_SECURE`, `PG_POOL_MAX` | leave `2`, `false` (plain HTTP until the WAF), `10` |

`backend.env`:

| Setting | Value |
|---|---|
| `DATABASE_URL` | staging URL, password percent-encoded (`@` becomes `%40`, `/` becomes `%2F`), database `eos_staging`, ending `?sslmode=disable` |
| `JWT_ACCESS_SECRET` | new: `openssl rand -base64 48`, **identical on both backends** |
| `PO_POLLING_ENABLED`, `DHM_ENABLED`, `COUPA_STAGING_INTEGRATION_ENABLED`, `ETA_REMINDER_ENABLED` | `false` |
| `OIDC_DISCOVERY_URL`, `OIDC_CLIENT_ID`, `OIDC_REDIRECT_URI` | empty (the Hub knows only production redirect URLs) |
| `SMTP_HOST`, `SMTP_PORT` | `mailpit`, `1025` |

### BE-A (172.28.85.51)

The same values, with these differences. Best: copy BE-B's two files and change the lines below.

```bash
scp <your-user>@172.28.96.51:/opt/eos-pilot/compose.env /opt/eos-pilot/compose.env
scp <your-user>@172.28.96.51:/opt/eos-pilot/backend.env /opt/eos-pilot/backend.env
chmod 600 /opt/eos-pilot/*.env
sed -i 's/^BIND_ADDR=.*/BIND_ADDR=172.28.85.51/; s/^MAILPIT_SMTP_BIND=.*/MAILPIT_SMTP_BIND=127.0.0.1/' /opt/eos-pilot/compose.env
sed -i 's/^SMTP_HOST=.*/SMTP_HOST=172.28.96.51/' /opt/eos-pilot/backend.env
```

Check the secret is the same on both backends without showing it. The two fingerprints must match:

```bash
grep -c '^JWT_ACCESS_SECRET=' /opt/eos-pilot/backend.env        # must print 1
grep '^JWT_ACCESS_SECRET=' /opt/eos-pilot/backend.env | sha256sum | cut -c1-12
```

### FE-B (172.28.96.50) and FE-A (172.28.85.50)

```bash
cd /opt/exim/deploy/zone-b-pilot
cp examples/compose.env.example /opt/eos-pilot/compose.env
cp examples/frontend.env.example /opt/eos-pilot/frontend.env
chmod 600 /opt/eos-pilot/*.env
nano /opt/eos-pilot/compose.env
nano /opt/eos-pilot/frontend.env
```

`compose.env`: `BIND_ADDR` = this server's IP, `EOS_SUBNET_FE=192.168.254.0/24`, `FRONTEND_PORT=8202`; fill the backend-only values too
(`EOS_SUBNET=192.168.253.0/24`, `BACKEND_PORT=13201`, unused here). `frontend.env`: `BACKEND_INTERNAL_URLS` starts as the two backends
and is switched to the ALB in step 8:

```
BACKEND_INTERNAL_URLS=http://172.28.85.51:13201,http://172.28.96.51:13201
```

## 4. Clean up what a cloned server carries

Run on every server before the preflight. Look first; remove only what is clearly stopped and not in use.

```bash
docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
crontab -l
grep -E 'cifs|nfs' /etc/fstab
ss -ltn | grep -E '13201|8202'
ip route | grep -E '192.168.253|192.168.254'
ip route get 172.30.1.94              # the Synology: must leave via the gateway on eth0, never dev br-...
```

| Finding | Action |
|---|---|
| Containers of production or another zone's apps | The servers must start clean: stop with the owner's agreement (`docker update --restart=no <name> && docker stop <name>`) or ask Infra |
| Old `eos-pilot-*` container, `Exited` | `docker rm <name>` |
| Port already used by another app | Pick another port in `compose.env`, tell Infra |
| Subnet already routed | Pick another free /24 in `compose.env` |
| Docker network in the VPC or office ranges (cloned) | `docker network rm <name>` once it shows no containers. Do not touch networks of running apps |
| Cron lines, or network mounts in `/etc/fstab`, copied from production | Comment them out. A clone mounts production folders at the next boot |
| Route to the Synology via `dev br-...` or an old gateway | Fix as the guideline phase 2 step 2 (ask Infra) |

## 5. BE-B, then BE-A: shared files, preflight, release

Shared files (both backends; skip if you set `STORAGE_REQUIRE_MOUNT=false`):

```bash
sudo mkdir -p /mnt/eos-pilot-nas && sudo chattr +i /mnt/eos-pilot-nas
sudo install -m 600 /dev/null /etc/eos-nas.cred && sudo nano /etc/eos-nas.cred     # username=...  password=...
printf '//172.30.1.94/APPs/dev/EOS-PILOT /mnt/eos-pilot-nas cifs credentials=/etc/eos-nas.cred,uid=0,gid=0,file_mode=0660,dir_mode=0770,vers=3.0,iocharset=utf8,noserverino,_netdev,nofail 0 0\n' | sudo tee -a /etc/fstab
sudo systemctl daemon-reload && sudo mount /mnt/eos-pilot-nas && findmnt /mnt/eos-pilot-nas
sudo mkdir -p /mnt/eos-pilot-nas/Import /mnt/eos-pilot-nas/Drafts
sudo touch /mnt/eos-pilot-nas/Import/.eos-mount /mnt/eos-pilot-nas/Drafts/.eos-mount
```

`uid=0,gid=0` because the EOS containers run as root. `chattr +i` stops anything writing to local disk while the share is not mounted.
Once `findmnt` shows the `cifs` mount, add `STORAGE_REQUIRE_NETWORK_FS=true` to `compose.env`: the backend then reports `"files":"cifs"`
and stays out of the ALB if the folder is only local.

Always run the preflight first. `release.sh` runs it too (set `SKIP_PREFLIGHT=1` only for a local test).

```bash
cd /opt/exim/deploy/zone-b-pilot
bash preflight.sh be                  # must end with "All checks passed"; warnings are fine
bash release.sh be
curl -s http://<this BE IP>:13201/api/v1/health/ready
```

Expected: `"status":"ready","database":"connected","storage":"ok"` (and `"files":"cifs"` with the network check on). On BE-A the preflight
also checks that Mailpit on BE-B answers on `172.28.96.51:1025`. `release.sh` builds the image, runs the schema migration **once** in a
one-off container, starts Mailpit (BE-B only, because `SMTP_HOST=mailpit`), then the backend. Running containers do not migrate.

## 6. FE-B, then FE-A: preflight and release

```bash
cd /opt/exim/deploy/zone-b-pilot
bash preflight.sh fe
bash release.sh fe
curl -sI http://<this FE IP>:8202/health | head -1                 # HTTP/1.1 200 OK
curl -s  http://<this FE IP>:8202/api/backend/health/ready         # {"success":true,...} through the frontend
```

Type the IP without a space before the colon.

## 7. Sign-in

SSO is off in the pilot, so give the testers a local login. On BE-B:

```bash
cd /opt/exim/deploy/zone-b-pilot
bash create-pilot-user.sh tester@energi-up.com        # prints a generated password once; copy it now
```

This adds one admin user to the **staging** database. Delete it in step 14.

## 8. Switch the frontends to the ALB

When Infra has finished the items in INFRA-REQUEST.md, on **both frontends** (FE-B first, test, then FE-A):

```bash
cd /opt/exim/deploy/zone-b-pilot
sed -i 's|^BACKEND_INTERNAL_URLS=.*|BACKEND_INTERNAL_URLS=http://172.28.92.68:13600,http://172.28.103.207:13600|' /opt/eos-pilot/frontend.env
sed -i 's|^CORS_ORIGINS=.*|CORS_ORIGINS=http://172.28.96.50:8202,http://172.28.85.50:8202,http://eos-pilot.kpndomain.com|' /opt/eos-pilot/compose.env
bash preflight.sh fe
bash release.sh fe
curl -s http://<this FE IP>:8202/api/backend/health/ready
```

The backends also need the new `CORS_ORIGINS` (they read it from their own `compose.env`): make the same change on BE-B and BE-A and run
`bash release.sh be` on each, one at a time (drain first, step 11). Use the zone addresses and port Infra actually gave you. A `502` or
timeout means the ALB sees no healthy backend: check the `eos-pilot-api` server group and the security group.

## 9. Open the test name from your PC

The ALB host rule sends `eos-pilot.kpndomain.com` to the frontends. No DNS record exists, so map the name yourself.

**(PC, PowerShell) Test without any change.** Use `curl.exe`; plain `curl` in PowerShell is a different command.

```powershell
curl.exe -i --resolve eos-pilot.kpndomain.com:80:172.28.92.68 http://eos-pilot.kpndomain.com/api/backend/health
```

`200` means host rule, frontend, backend and database all work. `404` means no host rule, `502/503` no healthy frontend, a timeout means
the address is wrong or blocked. Try the other zone address (`172.28.103.207`) if one does not answer.

**(PC) For the browser, choose one:**

1. Hosts file, in a PowerShell window opened with **Run as administrator**:

   ```powershell
   Add-Content C:\Windows\System32\drivers\etc\hosts "172.28.92.68  eos-pilot.kpndomain.com"
   ipconfig /flushdns
   ```

2. If the hosts file is blocked, start a separate Chrome window (close all Chrome windows first); the mapping disappears when you close it:

   ```powershell
   & "C:\Program Files\Google\Chrome\Application\chrome.exe" --host-resolver-rules="MAP eos-pilot.kpndomain.com 172.28.92.68" --user-data-dir="$env:TEMP\eos-test" http://eos-pilot.kpndomain.com
   ```

Use `http`, not `https`. TLS is on the ALB or WAF, not in the app (and `COOKIE_SECURE=false` for the same reason).

## 10. Test

Follow [TEST-STEPS.md](TEST-STEPS.md) and fill [PILOT-RESULTS.md](PILOT-RESULTS.md).

## 11. Day to day

- **Update a node:** drain it in the ALB (weight 0, wait about 30 s), `git fetch` + `checkout -B`, `bash release.sh be|fe`, wait for healthy,
  restore weight 100. One server at a time; backends first, then frontends.
- **After editing a settings file:** a plain restart does not re-read it. Run `bash release.sh be|fe` again (it recreates the container).
- **Roll back:** `bash release.sh be --rollback` (or `fe`). The migration is not undone.
- **Logs:** `docker logs eos-pilot-be-backend-1 --since 1h`; frontend: `docker logs eos-pilot-fe-frontend-1`; mail catcher: `docker logs eos-pilot-be-mailpit-1`.
- **After a patch or reboot, before restoring the weight:** `findmnt /mnt/eos-pilot-nas`, `ip route get 172.30.1.94`, `docker ps`.
- Never on a shared server: `systemctl restart docker`, edits to `/etc/docker/daemon.json`, `docker system prune`, `netplan apply`.

## 12. Troubleshooting

Causes seen in the guideline's PM pilot or in our own local run of these scripts; the EOS-specific ones are marked (EOS).

| Symptom | Cause | Fix |
|---|---|---|
| `curl https://github.com` prints nothing | no SNAT entry for the vSwitch | Infra |
| Preflight: unfilled settings (`<...>`) | a value still written as `<...>` | `grep -n '<' /opt/eos-pilot/*.env` and fill it |
| Preflight: `DATABASE_URL points at ...` (EOS) | the database name is not `eos_pilot*` or `eos_staging*` | use the staging database |
| Preflight: `BIND_ADDR ... is not an address of this server` | a copied value from the other server | set this server's IP |
| Container exits with code 255 | the same | the same |
| Preflight: `route to the Synology ... Docker bridge` | a cloned Docker network captures the route | remove it (step 4) |
| Preflight: shared Mailpit not reachable (BE-A) | BE-B not released yet, `MAILPIT_SMTP_BIND` not set there, or no security group rule for TCP 1025 | fix, then re-run |
| Backend not ready, `"storage":"drafts mount missing"` (EOS) | Synology not mounted, or `.eos-mount` missing | `findmnt`, `mount /mnt/eos-pilot-nas`, `touch` the markers |
| `"storage":"... not a network share"` (EOS) | `STORAGE_REQUIRE_NETWORK_FS=true` on a local folder | mount the share, or set it to false for a local test |
| Release: `Pool overlaps with other one` | subnet already used on this server | change `EOS_SUBNET` / `EOS_SUBNET_FE` |
| Release: `port is already allocated` | another app uses that port | change the port, tell Infra |
| Thrown back to the login page after a menu | `JWT_ACCESS_SECRET` differs between the backends | make them identical; `release.sh be` on both; sign in again |
| `ha-check`: token from one node rejected by the other | the same | the same |
| `Cannot read properties of undefined (reading 'searchParams')` | DB password not percent-encoded | encode it |
| `/ready` shows a database timeout | backend IP not on the RDS whitelist | add it |
| `/api` 502 on one frontend only | the ALB security group has no Allow for that frontend's /32 | ask Infra |
| `curl` in PowerShell: positional parameter error | `curl` is an alias | use `curl.exe` |
| Hosts file: access denied | PowerShell not elevated or blocked by security software | run as administrator, or use the Chrome flag |
| Direct `curl` from a frontend to a backend returns 200 | the security group allows the zone subnets | ask Infra, INFRA-REQUEST.md item 5 |

## 13. Known limits

- A POST in flight at the exact moment a backend is stopped (no drain) can return one 502/503. Drain first for planned work. The
  frontend proxy re-sends a POST only when nothing reached a backend.
- The rate limiter is kept per node (accepted: each node allows its own count).
- The pilot's outward jobs are off. "Jobs run once" is proven by one switched-on job (TEST-STEPS.md T7), not by all of them.
- Not proven by the pilot: Hub SSO across nodes (needs the production redirect URL), the real mail relay, partner allow-lists for both zones' NAT addresses.
- Database TLS is off (`DATABASE_SSL=false`), as staging is today, so the pilot does not prove the CA-file path. Production needs `DATABASE_SSL=true` with the ApsaraDB CA file in `/opt/eos-pilot/certs/apsaradb-ca.pem`.

## 14. Clean up (when a test ends)

On each server (`be` on the backends, `fe` on the frontends):

```bash
cd /opt/exim/deploy/zone-b-pilot
bash cleanup.sh be            # type eos_staging to confirm; removes containers, images, dumps; the staging database stays
bash cleanup.sh be --remove-settings     # after the write-up is sent
```

Also: delete the tester user from the staging database (`DELETE FROM refresh_tokens WHERE user_id=(SELECT id FROM users WHERE email='tester@energi-up.com'); DELETE FROM users WHERE email='tester@energi-up.com';`),
delete `APPs/dev/EOS-PILOT` and the `fstab` line and `/etc/eos-nas.cred` on both backends, remove the hosts-file line or close the test Chrome
window, ask Infra to remove the test host rule, server groups, internal listener and security group rules, remove the backend IPs from the RDS
whitelist, and update Infra's register. Delete any `pg_dump` backup when the test ends.

## 15. Production later

Same images and settings names, with the production plan in [../../docs/HA-PRODUCTION-CUTOVER.md](../../docs/HA-PRODUCTION-CUTOVER.md):
`BACKEND_INTERNAL_URLS` at the ALB listener addresses; the production database and Synology folder; **reuse today's `JWT_ACCESS_SECRET`** so
signed-in users stay signed in; SSO on with the production redirect URL registered; the four job flags switched on only **after** the old backend
is stopped; the DHM webhook keeps a direct path to a backend until the API Gateway exists; zero-downtime switch by changing the host nginx
`proxy_pass` and reloading.

## 16. Reusing this for another application

The deploy files are EOS's (images `eos-backend` / `eos-frontend`, folders `/opt/eos-*`, projects `eos-pilot-be` / `eos-pilot-fe`). For another app:
copy `docker-compose.ha.backend.yml`, `docker-compose.ha.frontend.yml` and `deploy/zone-b-pilot/`, rename `eos`, fill the table in section 0, and make sure
the application meets the guideline rules first (what EOS needed: health `live`/`ready`, API-only backend, shared secret and database sessions,
jobs that run once per interval, migrations once at release, graceful shutdown, strong-secret check, database TLS with the CA, files on the Synology).
Then run sections 1 to 10 in order.
