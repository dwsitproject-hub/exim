/**
 * Backend upstreams for the /api/backend proxy (server-side only).
 *
 * HA: BACKEND_INTERNAL_URLS = comma-separated list (the ALB internal listener's Zone A and Zone B addresses).
 * The proxy starts at a rotating position and falls over to the next address when one cannot be reached.
 * An address that fails twice in a row is skipped for 10 s (nginx max_fails=2 fail_timeout=10s, as in the guideline),
 * so a dead node does not add a failed attempt to every request. When every address is marked down, all are tried.
 * Idle connections: Node's fetch (undici) closes idle sockets after ~4 s, far below the ALB's 75 s idle timeout.
 * BACKEND_INTERNAL_URL (single value) keeps working and is used when the list is not set, so today's
 * deployment is unchanged.
 */

export function parseBackendUrls(env: NodeJS.ProcessEnv = process.env): string[] {
  const list = env.BACKEND_INTERNAL_URLS?.trim();
  const raw = list ? list.split(",") : [env.BACKEND_INTERNAL_URL ?? ""];
  return raw.map((u) => u.trim().replace(/\/$/, "")).filter(Boolean);
}

let cursor = 0;

export const MAX_FAILS = 2;
export const FAIL_TIMEOUT_MS = 10_000;

const health = new Map<string, { fails: number; downUntil: number }>();

/** A request to this address failed to connect (or the address answered 502/503/504). */
export function markFailure(url: string, now: number = Date.now()): void {
  const h = health.get(url) ?? { fails: 0, downUntil: 0 };
  h.fails += 1;
  if (h.fails >= MAX_FAILS) {
    h.downUntil = now + FAIL_TIMEOUT_MS;
    h.fails = 0;
  }
  health.set(url, h);
}

/** The address answered: forget earlier failures. */
export function markSuccess(url: string): void {
  health.delete(url);
}

export function isDown(url: string, now: number = Date.now()): boolean {
  return (health.get(url)?.downUntil ?? 0) > now;
}

/** Test helper. */
export function resetUpstreamHealth(): void {
  health.clear();
  cursor = 0;
}

/**
 * Upstreams in the order to try them: round-robin start, then the rest. Addresses marked down are tried last
 * (not dropped), so a wrongly marked address still gets a chance when the others fail.
 */
export function orderedUpstreams(urls: string[], now: number = Date.now()): string[] {
  if (urls.length <= 1) return urls;
  const start = cursor++ % urls.length;
  const rotated = [...urls.slice(start), ...urls.slice(0, start)];
  return [...rotated.filter((u) => !isDown(u, now)), ...rotated.filter((u) => isDown(u, now))];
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
