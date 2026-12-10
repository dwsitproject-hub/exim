# Test steps

Run these after the deployment in [DEPLOY-STEPS.md](DEPLOY-STEPS.md). Fill the results into [PILOT-RESULTS.md](PILOT-RESULTS.md). For another
application, change the IPs, ports, host name and container names (`eos-pilot-be-backend-1`, `eos-pilot-be-mailpit-1`, `eos-pilot-fe-frontend-1`).

Where to run: **BE** = on a backend server, **FE** = on a frontend server, **Any** = any Linux server in the network, **PC** = your computer (PowerShell).
All `bash ...` commands run from `/opt/exim/deploy/zone-b-pilot`. Stop only one container at a time, and wait until the ALB shows it healthy
again before the next test. Before anything else, on **every server**: `bash run-checks.sh prod before` (baseline for T12).

The sign-in used by the scripts is the tester from DEPLOY-STEPS.md step 7. Set it once per shell (clear the shell history afterwards):

```bash
export PILOT_USER=tester@energi-up.com PILOT_PASS='<password>'
```

## T1. Health of every part

**Any:**

```bash
for ip in 172.28.96.51 172.28.85.51; do curl -s http://$ip:13201/api/v1/health/ready; echo; done
for ip in 172.28.96.50 172.28.85.50; do curl -sI http://$ip:8202/health | head -1; curl -s http://$ip:8202/api/backend/health/ready; echo; done
```

Expected: `"status":"ready","database":"connected","storage":"ok"` four times (with `"files":"cifs"` when the network-share check is on) and
`HTTP/1.1 200 OK` twice. In the ALB console both server groups show every member healthy.

## T2. Cross-node checks (sign-in, tokens, sessions)

**BE-B**:

```bash
cd /opt/exim/deploy/zone-b-pilot
HA_NODE1=http://172.28.96.51:13201 HA_NODE2=http://172.28.85.51:13201 bash run-checks.sh app
```

Expected: `13/13 checks passed` and `PASS  ha-check passed`. The nine single-node checks (job locks, migration lock, pool survives killed database
sessions, storage mount) plus four cross-node ones: both backends ready with the same file store, a sign-in on node 1 is accepted by node 2, a session
saved by node 1 is refreshed by node 2 and back, a sign-out on node 2 is seen by node 1.

| FAIL | Meaning |
|---|---|
| `node 2 rejected the node 1 token (401)` | `JWT_ACCESS_SECRET` differs between the backends (DEPLOY-STEPS.md step 3) |
| `file store differs` | one backend has the Synology mounted and the other does not |
| `ECONNREFUSED` / fetch failed for one node | that backend is not running, or the container cannot reach its address: `docker ps -a`, `docker logs` |
| `login on node 1 answered 401` | wrong `PILOT_USER` / `PILOT_PASS` |

The check only signs in and out; it creates and changes nothing else.

## T3. Sign-in and navigation through the ALB name

**PC**, after DEPLOY-STEPS.md step 9. Open `http://eos-pilot.kpndomain.com`, sign in as the tester, open at least five different pages
(dashboard, shipments, a shipment's detail, PO intake, notifications) and reload a few times. Expected: no redirect to the login page, data loads
on every page.

## T4. Failover: one part stops suddenly

Open two windows. In window 1 start the loop, in window 2 stop a container a few seconds later. Each run takes about 45 seconds.

**Window 1, Any (Linux):**

```bash
for i in $(seq 1 150); do curl -s -o /dev/null -w "%{http_code}\n" --resolve eos-pilot.kpndomain.com:80:172.28.92.68 http://eos-pilot.kpndomain.com/api/backend/health; sleep 0.3; done | sort | uniq -c
```

**Window 1, PC (PowerShell) instead:**

```powershell
1..150 | ForEach-Object { curl.exe -s -o NUL -w "%{http_code}`n" --resolve eos-pilot.kpndomain.com:80:172.28.92.68 http://eos-pilot.kpndomain.com/api/backend/health; Start-Sleep -Milliseconds 300 } | Group-Object | Select-Object Count, Name
```

**Window 2:** run one of the lines below, wait for the loop to finish, then start the container again.

| Test | Where | Stop | Start again |
|---|---|---|---|
| Backend, Zone A Test | BE-A | `docker stop eos-pilot-be-backend-1` | `docker start eos-pilot-be-backend-1` |
| Backend, Zone B | BE-B | `docker stop eos-pilot-be-backend-1` | `docker start eos-pilot-be-backend-1` |
| Frontend, Zone A Test | FE-A | `docker stop eos-pilot-fe-frontend-1` | `docker start eos-pilot-fe-frontend-1` |
| Frontend, Zone B | FE-B | `docker stop eos-pilot-fe-frontend-1` | `docker start eos-pilot-fe-frontend-1` |

Expected: `150  200`. One or two `502`/`503` right when a part stops is normal: the ALB needs about 4 s (2 s interval, 2 failures) to notice. Record the counts.

The same test with one command (it stops this server's container, runs the loop, starts it again, and counts; add `PILOT_USER`/`PILOT_PASS` and the loop
also proves users stay signed in):

```bash
export PILOT_ALB_URL=http://172.28.92.68 PILOT_ALB_HOST=eos-pilot.kpndomain.com
bash run-checks.sh outage be            # on a backend server: 0 failed requests allowed
bash run-checks.sh outage fe            # on a frontend server
```

**Every backend down** (T4b): run `bash run-checks.sh outage be 30 1000` on BE-A and BE-B at the same time. Expected: `502` while both are down and
`200` again within about 10 s of the start (the script prints the seconds to the first 200).

**Zone B outage** (T4c): at the same time `bash run-checks.sh outage fe 30 40` on FE-B and `bash run-checks.sh outage be 30 40` on BE-B. Expected: a few
failures for at most about 8 s, then all 200.

## T5. Planned drain (no errors expected)

1. Start the loop from T4.
2. In the ALB console, set the weight of one `eos-pilot-api` member to **0**. Wait about 30 s.
3. Stop that backend's container, as in T4. Nothing uses it by then.
4. Expected: `150  200` and no `502`/`503`.
5. Start the container, wait until healthy, set the weight back to 100.

Repeat for one `eos-pilot-web` member.

## T6. Database connections cut

**BE** (one backend). This ends every session of the database user the pilot uses. With the shared staging database that includes the staging app, so
do it once at a quiet time:

```bash
export PILOT_FE_URL=http://172.28.96.50:8202
bash run-checks.sh dbdrop
```

Expected: `sessions killed: <n>` and `PASS  request after the DB drop: HTTP 200`. Run the T4 loop during it for the full proof: `150  200`, no container
restart needed, the page still loads and you stay signed in. Nothing to recover afterwards.

## T7. Scheduled jobs run once

The pilot's jobs are off. To prove "once", switch **one** job on in both backends, with Mailpit as the only SMTP, and put the log level on debug:

```bash
# BE-B, then BE-A, one at a time (drain first)
nano /opt/eos-pilot/backend.env      # ETA_REMINDER_ENABLED=true  and  LOG_LEVEL=debug
echo 'PILOT_JOB_TEST=eta' >> /opt/eos-pilot/compose.env     # the preflight refuses a job switched on unless this is set
bash release.sh be
```

Wait for the next tick of the job (its start line shows the interval: `docker logs eos-pilot-be-backend-1 2>&1 | grep -i "ETA reminder job started"`), then on both backends:

```bash
docker logs eos-pilot-be-backend-1 --since 24h 2>&1 | grep -i -E 'Job skipped|ETA reminder|lock held|another node ran'
```

Expected: the run happens on one backend; the other logs `Job skipped: lock held by another node` or `Job skipped: another node ran it this interval`.
Each reminder e-mail appears **once** in Mailpit (T8). Afterwards set both flags back (`ETA_REMINDER_ENABLED=false`, `LOG_LEVEL=info`), remove the `PILOT_JOB_TEST=eta` line from `compose.env` and release again. Never switch
a job on while the old staging app runs against the same database.

## T8. E-mail sent once

On BE-B, trigger an e-mail (use "forgot password" for the tester, or let the T7 job run), then:

```bash
bash run-checks.sh mail
```

Expected: each e-mail appears once in the list. To read them in a browser, open a PuTTY tunnel (Connection, SSH, Tunnels: source `28025` or your `MAILPIT_UI_PORT`,
destination `127.0.0.1:<that port>`) and open `http://localhost:<port>`. Check both backends for what they sent:

```bash
docker logs eos-pilot-be-backend-1 --since 15m 2>&1 | grep -i -E 'mail|smtp|reset|ECONN|ETIMEDOUT|EAUTH'
```

On BE-A, which has no Mailpit, a send that fails means `SMTP_HOST` (172.28.96.51) or the TCP 1025 rule is wrong:

```bash
docker exec eos-pilot-be-backend-1 sh -c 'nc -zv -w 5 "$SMTP_HOST" "$SMTP_PORT"'
```

No mail at all: the address is not an active, verified user, or the mail catcher is down (`docker ps` on BE-B).

## T9. Backends reachable only by the ALB

**FE-A and FE-B**, one at a time:

```bash
curl -m 5 -s -o /dev/null -w "%{http_code}\n" http://172.28.85.51:13201/api/v1/health/ready || echo "blocked"
curl -m 5 -s -o /dev/null -w "%{http_code}\n" http://172.28.96.51:13201/api/v1/health/ready || echo "blocked"
```

Expected: `blocked` or a timeout once Infra has locked it down. `200` means the security group still allows the frontends (INFRA-REQUEST.md item 5). From an
office laptop the backends and the internal listener must not answer at all:

```bash
PILOT_CLOSED_TARGETS="172.28.96.51:13201 172.28.85.51:13201 172.28.92.68:13600 172.28.103.207:13600" bash run-checks.sh closed
```

After any change, redo T3 and one T4 loop and check both `eos-pilot-api` members are healthy.

## T10. Shared files across zones

Skip if the pilot runs without the Synology. **BE-B**:

```bash
bash run-checks.sh files            # writes a marker into the shared folder and prints its name
```

**BE-A**: `bash run-checks.sh files-verify <name>`. Expected: `PASS ... visible here`. Then upload a file in the app (a shipment document) through the ALB name,
list the folder on both backends (`ls -lt /mnt/eos-pilot-nas/Import | head -5`) and download the file several times. Expected: it is listed on both and every
download works.

## T11. Rollback

On one backend or frontend: `bash release.sh be --rollback` (or `fe`), wait until healthy, run T1. Then `bash release.sh be` again to return to the current build.
Optional on the pilot; do it once before production.

## T12. Nothing outside the pilot changed

On **every server**, at the end: `bash run-checks.sh prod after`. Expected: `PASS  nothing outside the pilot changed on this server` (same containers that are not
`eos-pilot-*`, same listening ports, cron and `/etc/fstab` as in the baseline).

## Not covered by the pilot

Hub SSO across nodes (needs the production redirect URL), the real mail relay, partner calls (Syncera, Coupa, DHM) and their allow-lists for both zones, ApsaraDB failover
in production, WAF/Cloudflare behaviour. These are checked at the production cutover (docs/HA-PRODUCTION-CUTOVER.md).

## Record

For each test write the result, the counts and the date in PILOT-RESULTS.md and attach: the `run-checks.sh` outputs (saved in `/opt/eos-pilot/results/` on each
server), the loop counts, the ALB health screenshots, and the job log lines.
