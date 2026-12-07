/**
 * HA: every node must run with the same, real secrets. A node started with a default or missing secret
 * would sign tokens the other nodes reject (users bounce between logged in and out through the ALB).
 *
 * REQUIRE_STRONG_SECRETS=false (default): log a warning, keep today's behaviour.
 * REQUIRE_STRONG_SECRETS=true  (HA compose): refuse to start.
 */

const KNOWN_DEFAULTS = new Set([
  "change-me-in-production",
  "changeme",
  "change-me",
  "secret",
  "password",
  "testsecret",
]);

const MIN_LENGTH = 32;

export function findWeakSecrets(env: NodeJS.ProcessEnv = process.env): string[] {
  const problems: string[] = [];
  for (const name of ["JWT_ACCESS_SECRET", "JWT_REFRESH_SECRET"]) {
    const value = env[name]?.trim();
    // JWT_REFRESH_SECRET is unused (opaque DB tokens), so only complain about it when it is set to a default.
    if (!value) {
      if (name === "JWT_ACCESS_SECRET") problems.push(`${name} is not set`);
      continue;
    }
    if (KNOWN_DEFAULTS.has(value.toLowerCase())) problems.push(`${name} is a known default`);
    else if (name === "JWT_ACCESS_SECRET" && value.length < MIN_LENGTH) {
      problems.push(`${name} is shorter than ${MIN_LENGTH} characters`);
    }
  }
  return problems;
}

export function enforceSecrets(
  log: { warn: (msg: string, meta?: Record<string, unknown>) => void },
  env: NodeJS.ProcessEnv = process.env
): void {
  const problems = findWeakSecrets(env);
  if (problems.length === 0) return;
  const strict = (env.REQUIRE_STRONG_SECRETS ?? "false").toLowerCase() === "true";
  if (strict) {
    throw new Error(`Refusing to start: ${problems.join("; ")}`);
  }
  log.warn("Weak or default secrets (set REQUIRE_STRONG_SECRETS=true to refuse start)", { problems });
}
