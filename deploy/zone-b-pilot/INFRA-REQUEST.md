# Request to Infra: EOS on two frontends and two backends (Zone A Test + Zone B)

Send this before the ALB step. Ports and subnets below are our suggestions; tell us if one is taken. For another application, replace the names, IPs and
ports with the app's own (see DEPLOY-STEPS.md, section 0).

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
| Protocol, port | HTTP, a port reserved for EOS. Please assign one (we suggest 13600; PM uses 13000, KLIP, SLMS and Overtime have their own) |
| Name | eos-pilot-api-internal |
| Default action | Forward to eos-pilot-api |
| Request timeout | 120 s |
| Idle timeout | 75 s (longer than the frontend's idle connections) |
| X-Forwarded-For | Add |

Please send us the listener's two zone addresses and the port. The frontends need them as `BACKEND_INTERNAL_URLS`. We expect 172.28.92.68 and 172.28.103.207, as for the other apps.

## 4. Hostname rule for the test

On the existing HTTP listener, add a rule so that host header eos-pilot.kpndomain.com forwards to eos-pilot-web. No new DNS record is needed; we map the name in our hosts
file for the test. Please tell us the IP address of that HTTP listener.

## 5. Security groups

| Rule | Value |
|---|---|
| Allow ALB to frontends | 172.28.96.50:8202 and 172.28.85.50:8202 |
| Allow ALB to backends | 172.28.96.51:13201 and 172.28.85.51:13201 (health checks and traffic) |
| Allow frontends to the internal listener | 172.28.96.50 and 172.28.85.50 to the listener port, and Deny that port from everyone else (0.0.0.0/0), in the ALB's own security group (not the shared KPN-EUP group) |
| Mail catcher (test only) | TCP 1025 on 172.28.96.51 from 172.28.85.51 only |
| Backends reachable only by the ALB | After the test passes, we will ask you to remove direct frontend-to-backend access on 13201 (options as for the other apps: a dedicated ALB subnet, or a security group per role) |

How we verify: from 172.28.96.50 and 172.28.85.50, a direct request to the backends on 13201 must time out or be refused, the site must still open through the host
name, and both eos-pilot-api members must stay healthy. Please also confirm whether "Internal Interconnectivity" on KPN-EUP lets servers in the group reach each other on any port.

## 6. Staging database, files and mail (confirm only)

| Item | Needed |
|---|---|
| Staging RDS whitelist | Both backend servers (172.28.96.51, 172.28.85.51) |
| Staging RDS connections | 20 extra connections (10 per backend) |
| ApsaraDB CA file | For the staging instance, to verify TLS |
| Synology | Folder `APPs/dev/EOS-PILOT` with subfolders `Import` and `Drafts`, an SMB account that can write them, SMB (445) reachable from both backend servers |
| Servers | Start clean: nothing cloned from Zone A (containers, cron, network mounts); Internet through the NAT (SNAT entry per vSwitch); office route for the whole vSwitch ranges |
| Outbound | GitHub and Docker Hub from all four servers |

The pilot sends no real e-mail (a test mail catcher on 172.28.96.51) and calls no partner system.

## 7. Port and subnet register (information only)

| Item | Value |
|---|---|
| Backend port | 13201 |
| Frontend port | 8202 |
| Internal listener port | to be assigned (item 3; we suggest 13600) |
| Docker subnets | 192.168.253.0/24 on the backend servers, 192.168.254.0/24 on the frontend servers |

## 8. For production later

| Item | Note |
|---|---|
| Database TLS | The ApsaraDB CA file for the production instance; production RDS whitelist for the Zone B backend |
| ALB | The same groups and listener for production, with production IPs, and a host rule for the production name (EOS is a public app: Cloudflare, WAF, ALB, HTTPS listener with the certificate) |
| Files | Production Synology folder `APPs/EXIM` mounted on both production backends |
| Partners | Syncera, Coupa and DHM allow-lists updated with both zones' NAT addresses |
| SSO | Register the production redirect URL with the Hub |
| API Gateway | One candidate route: the DHM webhook (`POST /api/v1/integration/dhm/webhook`); see docs/API-ROUTES.md |
