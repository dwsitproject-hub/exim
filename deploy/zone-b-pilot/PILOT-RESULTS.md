# EOS Zone A Test + Zone B HA pilot: results and findings

Fill this in while you follow [TEST-STEPS.md](TEST-STEPS.md). Send it to the HA lead when T1 to T12 are done. This is the Gate 4 evidence in the guideline.

## Pilot details

| Item | Value |
|---|---|
| Dates | |
| Tested by | |
| Branch / commit (`git log --oneline -1`) | `feat/ha-zone-b` / |
| Database | staging (`eos_staging`) / own copy (`eos_pilot`) |
| BE-B / BE-A | 172.28.96.51 / 172.28.85.51 |
| FE-B / FE-A | 172.28.96.50 / 172.28.85.50 |
| Ports (backend, frontend, internal listener) | 13201, 8202, 13600 (as confirmed by Infra: ) |
| Test host name | eos-pilot.kpndomain.com |
| Files | Synology `APPs/dev/EOS-PILOT` / local folders (shared files NOT proven) |
| Jobs / SSO / mail during the pilot | off / off / Mailpit (T7 switched on `ETA_REMINDER_ENABLED` for the test only) |

## Results

| Test | Expected | Result (PASS / FAIL / SKIP) | Counts or output | Date | Notes |
|---|---|---|---|---|---|
| T1 Health of every part | 4 x ready, 2 x HTTP 200, ALB groups healthy | | | | |
| T2 Cross-node checks (`run-checks.sh app`) | 13 of 13 | | | | |
| T3 Sign-in and navigation through the ALB name | no redirect to login, data on every page | | | | |
| T4 Failover, backend in Zone A Test | 150 x 200 | | | | |
| T4 Failover, backend in Zone B | 150 x 200 | | | | |
| T4 Failover, frontend in Zone A Test | 150 x 200 | | | | |
| T4 Failover, frontend in Zone B | 150 x 200 | | | | |
| T4b Every backend down | 502 while down, 200 within about 10 s | | seconds to first 200: | | |
| T4c Zone B outage | a few failures for at most about 8 s | | | | |
| T5 Planned drain, backend | 150 x 200, no 5xx | | | | |
| T5 Planned drain, frontend | 150 x 200, no 5xx | | | | |
| T6 Database connections cut | request after the drop is 200, you stay signed in | | sessions killed: | | |
| T7 Scheduled job runs once | one backend runs it, the other skips | | | | |
| T8 E-mail sent once | each e-mail once in Mailpit | | | | |
| T9 Backends reachable only by the ALB | blocked from the frontends and from the office | | | | |
| T10 Shared files across zones | visible and downloadable from both backends | | | | |
| T11 Rollback | healthy after `--rollback`, T1 passes | | | | |
| T12 Nothing outside the pilot changed | no difference on any server | | | | |

## Findings

| # | Finding | Severity (blocks production / fix before / note) | Owner | Action and date |
|---|---|---|---|---|
| 1 | | | | |

## Attachments

- [ ] `run-checks.sh` outputs from `/opt/eos-pilot/results/` on every server
- [ ] The loop counts for T4 and T5
- [ ] ALB health screenshots (both server groups, all members healthy)
- [ ] Job log lines for T7 and the Mailpit list for T8
- [ ] The Infra request as sent, and Infra's answers (listener port and zone addresses)

## Not covered by the pilot

Hub SSO across nodes, the real mail relay, partner calls and allow-lists for both zones, WAF/Cloudflare. Plan: docs/HA-PRODUCTION-CUTOVER.md.

## Sign-off

| Role | Name | Date |
|---|---|---|
| App team | | |
| HA lead | | |
| Infra | | |
