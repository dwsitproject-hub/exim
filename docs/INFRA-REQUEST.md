# EOS Zone B and Zone A Test: request to Infra

Please set up the following for the EOS two-zone test. Servers: FE-B 172.28.96.50, BE-B 172.28.96.51, FE-A 172.28.85.50,
BE-A 172.28.85.51. Test hostname: `eos-pilot.kpndomain.com`. Ports are our suggestions; tell us if one is taken.

## 1. Server group eos-pilot-web (frontends)

| Setting | Value |
|---|---|
| Servers | 172.28.96.50:8202 and 172.28.85.50:8202, weight 100 each |
| Health check | HTTP, method HEAD, path /health, timeout 2 s, interval 2 s, healthy threshold 2, unhealthy threshold 2, status codes http_2xx only |
| Connection draining | On, 30 s |
| Session persistence | Off |

## 2. Server group eos-pilot-api (backends)

| Setting | Value |
|---|---|
| Servers | 172.28.96.51:13201 and 172.28.85.51:13201, weight 100 each |
| Health check | HTTP, method GET, path /api/v1/health/ready, timeout 2 s, interval 2 s, thresholds 2 / 2, status codes http_2xx only |
| Connection draining | On, 30 s |
| Session persistence | Off |

## 3. Internal listener for the backends (frontends only)

| Setting | Value |
|---|---|
| Protocol, port | HTTP, a port reserved for EOS. Please assign one (we suggest 13500; PM uses 13000, KLIP and SLMS have their own) |
| Name | eos-pilot-api-internal |
| Default action | Forward to eos-pilot-api |
| Request timeout | 120 s |
| Idle timeout | 75 s (longer than the frontend's idle connections) |
| X-Forwarded-For | Add |

Please send us the listener's two zone addresses and the port. The frontends need them as `BACKEND_INTERNAL_URLS`. We expect
172.28.92.68 and 172.28.103.207, as for the other apps.

## 4. Hostname rule for the test

On the existing HTTP listener, add a rule so that host header `eos-pilot.kpndomain.com` forwards to eos-pilot-web. No new DNS
record is needed; we map the name in our local hosts file for the test.

## 5. Security groups

- Allow ALB to 172.28.96.50:8202, 172.28.85.50:8202, 172.28.96.51:13201 and 172.28.85.51:13201.
- Allow the frontends (172.28.96.50 and 172.28.85.50) to the internal listener port, and Deny the same port from everyone else
  (0.0.0.0/0), in the ALB's own security group (not the shared KPN-EUP group).
- Allow TCP 1025 on 172.28.96.51 from 172.28.85.51 only (the shared test mail catcher).
- After the test passes, we will ask you to remove direct frontend-to-backend access on 13201, so backends are reachable only
  through the ALB.

## 6. Port and subnet register (information only)

| Item | Value |
|---|---|
| Backend port | 13201 |
| Frontend port | 8202 |
| Internal listener port | to be assigned (item 3) |
| Docker subnets | 192.168.253.0/24 on the backend servers, 192.168.254.0/24 on the frontend servers |

## 7. Other items we need

- Staging RDS (ApsaraDB): whitelist 172.28.85.51 and 172.28.96.51 (the existing staging database and user are reused), and send us
  the ApsaraDB CA file.
- Synology: folder `APPs/dev/EOS-PILOT` with subfolders `Import` and `Drafts`, and an SMB account that can write them, reachable
  from 172.28.85.51 and 172.28.96.51 (SMB 445). This is separate from production files.
- Internet access (SNAT entry) and the office route for both vSwitch ranges, if not already in place for the new servers.
- The four servers must start clean: nothing cloned from Zone A (containers, cron, network mounts).
