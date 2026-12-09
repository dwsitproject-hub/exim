/**
 * Environment config loader.
 * All configurable values from env; no hardcoded secrets.
 */

import dotenv from "dotenv";
import path from "path";

// Load root .env first (e.g. EOS/.env when running from EOS/backend), then backend .env so local overrides work
const backendDir = path.resolve(__dirname, "../..");
const rootEnv = path.join(backendDir, "..", ".env");
dotenv.config({ path: rootEnv });
dotenv.config();

const getEnv = (key: string, defaultValue?: string): string => {
  const value = process.env[key] ?? defaultValue;
  if (value === undefined) {
    throw new Error(`Missing required environment variable: ${key}`);
  }
  return value;
};

const getEnvOptional = (key: string, defaultValue?: string): string | undefined => {
  return process.env[key] ?? defaultValue;
};

/**
 * Local storage root: explicit STORAGE_LOCAL_PATH, or Synology layout
 * `{STORAGE_SYNOLOGY_ROOT}/{STORAGE_DEPLOYMENT}/{STORAGE_PROJECT_SLUG}` (e.g. dev/EOS for dev integration).
 */
/**
 * Express `trust proxy` for accurate `req.ip` behind reverse proxies (Docker, Next.js rewrites, nginx).
 * express-rate-limit rejects boolean `true` (too permissive); use a hop count (e.g. 1) or an Express subnet string.
 * Omit TRUST_PROXY to keep Express default (false) when no proxy forwards X-Forwarded-For.
 */
function parseTrustProxy(): boolean | number | string | undefined {
  const raw = getEnvOptional("TRUST_PROXY")?.trim();
  if (!raw) return undefined;
  const lower = raw.toLowerCase();
  if (lower === "false" || lower === "0") return false;
  if (lower === "true" || lower === "yes") return 1;
  if (/^\d+$/.test(raw)) {
    const n = parseInt(raw, 10);
    return n <= 0 ? false : n;
  }
  return raw;
}

function resolveStorageLocalPath(): string {
  const explicit = getEnvOptional("STORAGE_LOCAL_PATH")?.trim();
  if (explicit) return explicit;

  const root = getEnvOptional("STORAGE_SYNOLOGY_ROOT")?.trim();
  const deployment = getEnvOptional("STORAGE_DEPLOYMENT")?.trim();
  const project = getEnvOptional("STORAGE_PROJECT_SLUG")?.trim();
  if (root && deployment && project) {
    return path.join(root, deployment, project);
  }

  return "./uploads";
}

/** Parse JWT_ACCESS_EXPIRES_IN / JWT_REFRESH_EXPIRES_IN (e.g. "4h", "7d") to milliseconds. */
function parseJwtDurationToMs(exp: string): number {
  const match = exp.match(/^(\d+)(s|m|h|d)$/i);
  if (!match) return 3600 * 1000;
  const n = parseInt(match[1]!, 10);
  const unit = match[2]!.toLowerCase();
  let seconds: number;
  if (unit === "s") seconds = n;
  else if (unit === "m") seconds = n * 60;
  else if (unit === "h") seconds = n * 3600;
  else if (unit === "d") seconds = n * 86400;
  else seconds = 3600;
  return seconds * 1000;
}

export const config = {
  nodeEnv: getEnvOptional("NODE_ENV", "development"),
  /** When set, applied as `app.set("trust proxy", value)`. See parseTrustProxy. */
  trustProxy: parseTrustProxy(),
  port: (() => {
    const raw = getEnvOptional("PORT", "3003") ?? "3003";
    const n = parseInt(raw, 10);
    return Number.isNaN(n) ? 3003 : n;
  })(),
  database: {
    url: getEnv("DATABASE_URL"),
    /**
     * TLS to Postgres. Set DATABASE_SSL=true for ApsaraDB, or put sslmode=require on DATABASE_URL.
     * DATABASE_SSL=false disables TLS even if the URL has sslmode.
     */
    ssl: ((): boolean | undefined => {
      const raw = getEnvOptional("DATABASE_SSL")?.trim().toLowerCase();
      if (raw === "true" || raw === "1" || raw === "yes") return true;
      if (raw === "false" || raw === "0" || raw === "no") return false;
      return undefined;
    })(),
    /** Default false: ApsaraDB often uses a CA not in the container trust store. Set true with sslmode=verify-full. */
    sslRejectUnauthorized:
      (getEnvOptional("DATABASE_SSL_REJECT_UNAUTHORIZED", "false") ?? "false").toLowerCase() !==
      "false",
    /** HA: path to the ApsaraDB CA bundle (PEM). When set, the server certificate is verified against it. */
    sslCaPath: getEnvOptional("DATABASE_SSL_CA_PATH")?.trim() || undefined,
    /** HA: per-container pool size. Two backend nodes double the connections; check RDS max_connections. */
    poolMax: (() => {
      const n = parseInt(getEnvOptional("PG_POOL_MAX", "20") ?? "20", 10);
      return Number.isNaN(n) || n < 1 ? 20 : n;
    })(),
  },
  /**
   * HA: serialize background jobs across nodes with Postgres advisory locks.
   * Default false = today's single-node behaviour. Set true on every node in an HA deployment.
   */
  jobLocks: {
    enabled: (getEnvOptional("JOB_LOCKS_ENABLED", "false") ?? "false").toLowerCase() === "true",
  },
  /** HA: how long SIGTERM waits for in-flight requests before forcing exit (ms). */
  shutdownTimeoutMs: (() => {
    const n = parseInt(getEnvOptional("SHUTDOWN_TIMEOUT_MS", "25000") ?? "25000", 10);
    return Number.isNaN(n) || n < 1000 ? 25000 : n;
  })(),
  /** HA: serve only /api/v1/* (drops the GET / banner). The backend must not expose anything else to the ALB. */
  backendApiOnly: (getEnvOptional("BACKEND_API_ONLY", "false") ?? "false").toLowerCase() === "true",
  jwt: {
    accessSecret: getEnvOptional("JWT_ACCESS_SECRET"),
    /** Unused: refresh tokens are opaque DB rows. Kept for future JWT-based refresh or ops consistency. */
    refreshSecret: getEnvOptional("JWT_REFRESH_SECRET"),
    accessExpiresIn: getEnvOptional("JWT_ACCESS_EXPIRES_IN", "4h"),
    refreshExpiresIn: getEnvOptional("JWT_REFRESH_EXPIRES_IN", "4h"),
    /** HttpOnly refresh cookie maxAge; must match DB refresh expiry (see auth-cookies). */
    refreshExpiresInMs: parseJwtDurationToMs(
      getEnvOptional("JWT_REFRESH_EXPIRES_IN", "4h") ?? "4h"
    ),
  },
  storage: {
    type: getEnvOptional("STORAGE_TYPE", "local"),
    localPath: resolveStorageLocalPath(),
    /**
     * Local-only root for draft documents (e.g. PIB DRAFT) that must not land on Synology.
     * Defaults to ./uploads-draft relative to the backend process cwd.
     */
    draftLocalPath: getEnvOptional("STORAGE_DRAFT_LOCAL_PATH", "./uploads-draft") ?? "./uploads-draft",
    /**
     * HA: when true, /health/ready fails (503) unless the storage mount is present, i.e. the marker file
     * exists inside STORAGE_LOCAL_PATH and STORAGE_DRAFT_LOCAL_PATH. In HA, point the draft path at a
     * separate folder on the shared Synology mount so both zones see the same drafts.
     */
    requireMount: (getEnvOptional("STORAGE_REQUIRE_MOUNT", "false") ?? "false").toLowerCase() === "true",
    mountMarker: getEnvOptional("STORAGE_MOUNT_MARKER", ".eos-mount") ?? ".eos-mount",
    /**
     * HA: when true (with requireMount), the two roots must also be a network file system (cifs/smb3/nfs),
     * read from /proc/self/mountinfo. A marker file alone can be faked by a local folder; this cannot.
     * /health/ready reports the type found, e.g. files: "cifs".
     */
    requireNetworkFs: (getEnvOptional("STORAGE_REQUIRE_NETWORK_FS", "false") ?? "false").toLowerCase() === "true",
  },
  log: {
    level: getEnvOptional("LOG_LEVEL", "info"),
  },
  cors: {
    origins: getEnvOptional("CORS_ORIGINS")?.split(",").map((s) => s.trim()).filter(Boolean) ?? [],
  },
  /** Set true when the API is only served over HTTPS so auth cookies use the Secure flag. */
  cookieSecure: (getEnvOptional("COOKIE_SECURE", "false") ?? "false").toLowerCase() === "true",
  poPolling: {
    enabled: (getEnvOptional("PO_POLLING_ENABLED", "false") ?? "false") === "true",
    intervalMs: (() => {
      const raw = getEnvOptional("PO_POLLING_INTERVAL_MS", "300000") ?? "300000";
      const n = parseInt(raw, 10);
      return Number.isNaN(n) ? 5 * 60 * 1000 : Math.max(60000, n);
    })(),
    saasApiBaseUrl: (getEnvOptional("SAAS_PO_API_BASE_URL", "") ?? "").replace(/\/+$/, ""),
    clientId: getEnvOptional("SYNCERA_CLIENT_ID", "") ?? "",
    clientSecret: getEnvOptional("SYNCERA_CLIENT_SECRET", "") ?? "",
    lookbackDays: (() => {
      const raw = getEnvOptional("SYNCERA_POLL_LOOKBACK_DAYS", "14") ?? "14";
      const n = parseInt(raw, 10);
      if (Number.isNaN(n)) return 14;
      return Math.min(90, Math.max(1, n));
    })(),
    company: (() => {
      const raw = (getEnvOptional("SYNCERA_COMPANY", "") ?? "").trim();
      return raw || undefined;
    })(),
    requestTimeoutMs: (() => {
      const raw = getEnvOptional("SYNCERA_REQUEST_TIMEOUT_MS", "30000") ?? "30000";
      const n = parseInt(raw, 10);
      return Number.isNaN(n) ? 30000 : Math.max(5000, n);
    })(),
  },
  /** Coupa: `purchase_orders` → `import_purchase_order` (OAuth2 client credentials or static token). */
  coupa: {
    enabled: (getEnvOptional("COUPA_STAGING_INTEGRATION_ENABLED", "false") ?? "false") === "true",
    baseUrl: (getEnvOptional("COUPA_BASE_URL", "") ?? "").replace(/\/+$/, ""),
    /** Optional when using OAuth2 client credentials (COUPA_CLIENT_ID / COUPA_CLIENT_SECRET). */
    accessToken: getEnvOptional("COUPA_API_ACCESS_TOKEN", "") ?? "",
    clientId: getEnvOptional("COUPA_CLIENT_ID", "") ?? "",
    clientSecret: getEnvOptional("COUPA_CLIENT_SECRET", "") ?? "",
    /**
     * OAuth2 token URL. If empty, dev uses `COUPA_BASE_URL` + `/oauth2/tokens` (confirm in Coupa API docs for your host).
     */
    oauthTokenUrl: getEnvOptional("COUPA_OAUTH_TOKEN_URL", "") ?? "",
    oauthScope: getEnvOptional("COUPA_OAUTH_SCOPE", "") ?? "",
    /**
     * Full URL or path relative to COUPA_BASE_URL, e.g. /api/purchase_orders?status=issued
     * (exact path depends on your Coupa tenant API version).
     */
    issuedListPathOrUrl: getEnvOptional("COUPA_ISSUED_POS_PATH", "/") ?? "/",
    requestTimeoutMs: (() => {
      const raw = getEnvOptional("COUPA_REQUEST_TIMEOUT_MS", "30000") ?? "30000";
      const n = parseInt(raw, 10);
      return Number.isNaN(n) ? 30000 : Math.max(5000, n);
    })(),
    ingestIntervalMs: (() => {
      const raw = getEnvOptional("COUPA_INGEST_INTERVAL_MS", "300000") ?? "300000";
      const n = parseInt(raw, 10);
      return Number.isNaN(n) ? 5 * 60 * 1000 : Math.max(60000, n);
    })(),
    processorIntervalMs: (() => {
      const raw = getEnvOptional("COUPA_PROCESSOR_INTERVAL_MS", "120000") ?? "120000";
      const n = parseInt(raw, 10);
      return Number.isNaN(n) ? 120_000 : Math.max(30_000, n);
    })(),
  },
  /** Registration: allow any email when true (e.g. development); otherwise only ALLOWED_EMAIL_DOMAIN. */
  auth: {
    allowAnyEmail: (getEnvOptional("ALLOW_ANY_EMAIL", "false") ?? "false").toLowerCase() === "true",
    allowedEmailDomain: getEnvOptional("ALLOWED_EMAIL_DOMAIN", "energi-up.com") ?? "energi-up.com",
    /**
     * Base URL of frontend for verification, reset, and SSO post-login redirects.
     * If multiple comma-separated origins are provided (legacy CORS config), the first is used.
     */
    frontendBaseUrl: (() => {
      const raw = (getEnvOptional("FRONTEND_BASE_URL", "http://localhost:3000") ?? "http://localhost:3000").trim();
      const first = raw.split(",")[0].trim();
      return first.replace(/\/$/, "");
    })(),
  },
  /**
   * DWS Hub OIDC (public client + PKCE — no client_secret).
   * All three of discoveryUrl, clientId, redirectUri must be set to enable SSO routes.
   */
  oidc: (() => {
    const discoveryUrl = getEnvOptional("OIDC_DISCOVERY_URL")?.trim() || "";
    const clientId = getEnvOptional("OIDC_CLIENT_ID")?.trim() || "";
    const redirectUriRaw = getEnvOptional("OIDC_REDIRECT_URI")?.trim() || "";
    if (redirectUriRaw.includes(",")) {
      throw new Error("OIDC_REDIRECT_URI must be a single URL (no commas)");
    }
    const redirectUri = redirectUriRaw.replace(/\/$/, "");
    const scopes = (getEnvOptional("OIDC_SCOPES", "openid email profile") ?? "openid email profile").trim();
    const enabled = Boolean(discoveryUrl && clientId && redirectUri);
    return { enabled, discoveryUrl, clientId, redirectUri, scopes };
  })(),
  /** Display name and assets for transactional emails (password reset, etc.). */
  email: {
    appName: getEnvOptional("EMAIL_APP_NAME", "EOS") ?? "EOS",
    /** Absolute URL to logo image; if unset, defaults to FRONTEND_BASE_URL/faveicon/android-chrome-192x192.png */
    logoUrl: getEnvOptional("EMAIL_LOGO_URL"),
  },
  /** Fallback IDR per 1 USD when DHM has no USD→IDR rate for the report as-of date. Default 16500. */
  dashboard: {
    idrPerUsd: (() => {
      const raw = getEnvOptional("DASHBOARD_IDR_PER_USD", "16500") ?? "16500";
      const n = parseFloat(raw);
      return Number.isFinite(n) && n > 0 ? n : 16500;
    })(),
  },
  /** PO PDF upload — optional Claude assist for unknown layouts / incomplete item capture. */
  poPdfClaude: {
    enabled: (getEnvOptional("PO_PDF_CLAUDE_ENABLED", "false") ?? "false").toLowerCase() === "true",
    apiKey: getEnvOptional("ANTHROPIC_API_KEY", "") ?? "",
    model: getEnvOptional("PO_PDF_CLAUDE_MODEL", "claude-haiku-4-5") ?? "claude-haiku-4-5",
    maxTokens: (() => {
      const raw = getEnvOptional("PO_PDF_CLAUDE_MAX_TOKENS", "8192") ?? "8192";
      const n = parseInt(raw, 10);
      return Number.isNaN(n) ? 8192 : Math.min(16384, Math.max(1024, n));
    })(),
  },
  /** Import shipment ETA H-2 / H-1 in-app notifications to linked PO claimers (Asia/Jakarta). */
  etaReminder: {
    enabled: (getEnvOptional("ETA_REMINDER_ENABLED", "true") ?? "true").toLowerCase() === "true",
    runHourJakarta: (() => {
      const raw = getEnvOptional("ETA_REMINDER_RUN_HOUR_JAKARTA", "7") ?? "7";
      const n = parseInt(raw, 10);
      return Number.isNaN(n) ? 7 : Math.min(23, Math.max(0, n));
    })(),
    runMinuteJakarta: (() => {
      const raw = getEnvOptional("ETA_REMINDER_RUN_MINUTE_JAKARTA", "0") ?? "0";
      const n = parseInt(raw, 10);
      return Number.isNaN(n) ? 0 : Math.min(59, Math.max(0, n));
    })(),
  },
  /**
   * DHM (Data Hub Management) master-data hub. EOS consumes two masters: `company` (vendor/supplier)
   * and `exchange_rate` (read-only). Auth is the application key pair (X-DHM-Public-Key / Private-Key).
   */
  dhm: {
    enabled: (getEnvOptional("DHM_ENABLED", "false") ?? "false").toLowerCase() === "true",
    baseUrl: (getEnvOptional("DHM_BASE_URL", "") ?? "").replace(/\/+$/, ""),
    publicKey: getEnvOptional("DHM_PUBLIC_KEY", "") ?? "",
    privateKey: getEnvOptional("DHM_PRIVATE_KEY", "") ?? "",
    webhookSecret: getEnvOptional("DHM_WEBHOOK_SECRET", "") ?? "",
    requestTimeoutMs: (() => {
      const raw = getEnvOptional("DHM_REQUEST_TIMEOUT_MS", "10000") ?? "10000";
      const n = parseInt(raw, 10);
      return Number.isNaN(n) ? 10000 : Math.max(2000, n);
    })(),
    /** Reconciliation poll interval; webhooks are the fast path, this is the safety net (prefer both). */
    syncIntervalMs: (() => {
      const raw = getEnvOptional("DHM_SYNC_INTERVAL_MS", "900000") ?? "900000";
      const n = parseInt(raw, 10);
      return Number.isNaN(n) ? 15 * 60 * 1000 : Math.max(60000, n);
    })(),
    syncPageLimit: (() => {
      const raw = getEnvOptional("DHM_SYNC_PAGE_LIMIT", "200") ?? "200";
      const n = parseInt(raw, 10);
      return Number.isNaN(n) ? 200 : Math.min(500, Math.max(1, n));
    })(),
    /** Reject webhook deliveries older than this many seconds (replay protection). */
    webhookToleranceSeconds: (() => {
      const raw = getEnvOptional("DHM_WEBHOOK_TOLERANCE_SECONDS", "300") ?? "300";
      const n = parseInt(raw, 10);
      return Number.isNaN(n) ? 300 : Math.max(10, n);
    })(),
  },
  smtp: {
    host: getEnvOptional("SMTP_HOST", "localhost"),
    port: (() => {
      const raw = getEnvOptional("SMTP_PORT", "587") ?? "587";
      const n = parseInt(raw, 10);
      return Number.isNaN(n) ? 587 : n;
    })(),
    secure: (getEnvOptional("SMTP_SECURE", "false") ?? "false").toLowerCase() === "true",
    user: getEnvOptional("SMTP_USER"),
    /** SMTP_PASS or SMTP_PASSWORD (both supported). Use `||` so Docker's empty SMTP_PASS does not hide SMTP_PASSWORD. */
    pass: getEnvOptional("SMTP_PASS") || getEnvOptional("SMTP_PASSWORD"),
    from: getEnvOptional("SMTP_FROM", "noreply@energi-up.com"),
  },
} as const;

export type Config = typeof config;
