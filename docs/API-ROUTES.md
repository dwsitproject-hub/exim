# EOS route inventory (API Gateway candidates)

Guideline v4, "Who calls what": the API Gateway carries **external systems only**, and it is a placeholder until Infra builds it
(decision D11). Our job now is to list the candidate routes. **Configure nothing yet**: external callers keep today's path.

How to read this: every route below is under the backend prefix `/api/v1`. Browsers never call the backend directly. They call
the frontend at `/api/backend/...`, and the frontend proxy forwards to the backend nodes (ALB internal listener). So browser routes
are **not** gateway candidates.

## 1. Candidates for the API Gateway (called by external systems)

| Route | Caller | Auth | Notes |
|-------|--------|------|-------|
| `POST /api/v1/integration/dhm/webhook` | DHM (Data Hub Management) | HMAC signature in `X-DHM-Signature-256`, checked on the raw body | The only inbound external route in this repo. Raw body (2 MB limit) and the signature must reach EOS **unchanged**: no JSON rewrite, no body transformation at the gateway. DHM sends a stable `Delivery-Id`; deliveries are de-duplicated in `dhm_webhook_deliveries`, so a retry is safe. Needs the DHM secret (`DHM_WEBHOOK_SECRET`) on every backend node, the same value |

Until the gateway exists, DHM keeps calling EOS on today's path. After cutover, check where DHM's webhook URL points and tell the
DHM owner the new address (hostname list below).

## 2. Not gateway candidates

| Group | Routes | Why |
|-------|--------|-----|
| Browser API through the frontend | `/auth/*` (login, refresh, logout, me, verify-email, forgot/reset-password), `/users`, `/notifications`, `/po`, `/shipments/*` (incl. notes, documents, bids, PO couple/decouple), `/dashboard/*`, `/masters/*` (incl. `POST /masters/dhm/sync`, `GET /masters/dhm/health`) | Called only by the EOS frontend on behalf of a signed-in user. Path: user, ALB, frontend, `/api/backend`, ALB internal listener, backend |
| Hub sign-in (OIDC) | `GET /auth/oidc/status`, `/auth/oidc/login`, `/auth/oidc/callback` (callback also exists as a frontend route) | The browser is redirected to the DWS Hub and back. The Hub is private (`dwshub.kpndomain.com`) and never goes through the gateway |
| Health | `GET /health`, `/health/live`, `/health/ready` | ALB and monitoring only. Never published to users or partners |

## 3. Outbound calls (EOS is the caller, nothing to publish)

| Target | What | Switch |
|--------|------|--------|
| Syncera | PO polling | `PO_POLLING_ENABLED` |
| Coupa | staging ingest and processor (module not in this repo) | `COUPA_STAGING_INTEGRATION_ENABLED` |
| DHM | master-data sync (company, vendor) | `DHM_ENABLED` |
| DWS Hub | OIDC login, token, JWKS | `OIDC_DISCOVERY_URL`, `OIDC_CLIENT_ID`, `OIDC_REDIRECT_URI` |
| SMTP relay | notification and ETA reminder e-mail | `SMTP_HOST`, `ETA_REMINDER_ENABLED` |
| Claude API | PO PDF extraction (paid) | `PO_PDF_CLAUDE_ENABLED` |

Partners that allow-list EOS's outgoing address (Syncera, Coupa, DHM) see the **NAT address of the zone** that runs the job
(decision D7: SNAT per zone, partner allow-lists not yet updated). Ask each partner to allow both zones' NAT addresses before
cutover. Jobs run on one node at a time (database lock), but which node, and so which zone, can change.

## 4. Hostnames to send to Infra

| Name | Used for | Class |
|------|----------|-------|
| `exim.energi-up.com` (production, confirm) | users | public: Cloudflare, WAF, ALB, frontend |
| `eos-pilot.kpndomain.com` (test) | the pilot, hosts-file line only | internal |
| `<redirect host>/api/auth/oidc/callback` | Hub OIDC redirect (`OIDC_REDIRECT_URI`) | must be registered at the Hub for the real hostname |
| DHM webhook URL | DHM to EOS | external, gateway candidate |
| `CORS_ORIGINS` | every name a browser opens | env, differs per environment |

Moving between exposure classes (public and internal) needs an architecture review. EOS is a public app, so outside users keep
e-mail and password sign-in; the Hub works only from the office or VPN.

## 5. Keeping this list true

Add a row whenever a route is added for an external caller. Check with:

```bash
grep -rn "app.use(\"/api/v1" backend/src/app/index.ts      # mounted groups
grep -rniE "webhook|callback" backend/src --include=*.ts -l # inbound candidates
```
