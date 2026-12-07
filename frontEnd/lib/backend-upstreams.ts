/**
 * Backend upstreams for the /api/backend proxy (server-side only).
 *
 * HA: BACKEND_INTERNAL_URLS = comma-separated list (the ALB internal listener's Zone A and Zone B addresses).
 * The proxy starts at a rotating position and falls over to the next address when one cannot be reached.
 * BACKEND_INTERNAL_URL (single value) keeps working and is used when the list is not set, so today's
 * deployment is unchanged.
 */

export function parseBackendUrls(env: NodeJS.ProcessEnv = process.env): string[] {
  const list = env.BACKEND_INTERNAL_URLS?.trim();
  const raw = list ? list.split(",") : [env.BACKEND_INTERNAL_URL ?? ""];
  return raw.map((u) => u.trim().replace(/\/$/, "")).filter(Boolean);
}

let cursor = 0;

/** Upstreams in the order to try them: round-robin start, then the rest. */
export function orderedUpstreams(urls: string[]): string[] {
  if (urls.length <= 1) return urls;
  const start = cursor++ % urls.length;
  return [...urls.slice(start), ...urls.slice(0, start)];
}

/** Error codes meaning the request never reached a backend, so even a POST can safely go to the next address. */
const NOT_SENT_CODES = new Set([
  "ECONNREFUSED",
  "ENOTFOUND",
  "EAI_AGAIN", // DNS lookup failed (e.g. a stopped container in Docker, a down name): nothing was sent
  "EHOSTUNREACH",
  "ENETUNREACH",
  "UND_ERR_CONNECT_TIMEOUT",
]);

export function wasNotSent(err: unknown): boolean {
  const code = (err as { cause?: { code?: string }; code?: string })?.cause?.code ?? (err as { code?: string })?.code;
  return code !== undefined && NOT_SENT_CODES.has(code);
}

export function isIdempotent(method: string): boolean {
  return method === "GET" || method === "HEAD" || method === "OPTIONS";
}
