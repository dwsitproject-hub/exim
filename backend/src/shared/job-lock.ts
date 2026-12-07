/**
 * Cross-node job serialization with Postgres session-level advisory locks.
 *
 * In an HA deployment every backend node starts the same timers. `withJobLock` lets exactly one node run a
 * given tick; the others skip it. The lock lives on a dedicated connection, so if the holding node dies the
 * connection closes and Postgres releases the lock automatically.
 *
 * The lock alone only stops two nodes running at the same instant. Interval jobs also pass `minIntervalMs`:
 * a node must then "claim" the slot in job_last_run (one atomic upsert), so across all nodes the job runs
 * about once per interval instead of once per node per interval.
 *
 * JOB_LOCKS_ENABLED=false (default) keeps today's single-node behaviour: the job just runs.
 */

import type { PoolClient } from "pg";
import { config } from "../config/index.js";
import { getPool } from "../db/index.js";
import { logger } from "../utils/logger.js";

/** Stable lock keys. Never reuse a key for a different job. */
export const JOB_LOCK_KEYS = {
  poPolling: "eos:job:po-polling",
  etaReminder: "eos:job:eta-reminder",
  dhmSync: "eos:job:dhm-sync",
  coupaIngest: "eos:job:coupa-ingest",
  coupaProcessor: "eos:job:coupa-processor",
  migrations: "eos:migrations",
} as const;

export type JobLockKey = (typeof JOB_LOCK_KEYS)[keyof typeof JOB_LOCK_KEYS];

/** Fraction of the interval that must have passed since the last start; absorbs timer drift between nodes. */
const CLAIM_TOLERANCE = 0.8;

/**
 * Atomically claim this interval's run. True when the last start is old enough (or never), and records now.
 * Fails open (returns true, logs an error) if the table is missing, so a missed migration cannot stop jobs.
 */
async function claimSlot(client: PoolClient, key: string, minIntervalMs: number): Promise<boolean> {
  try {
    const { rowCount } = await client.query(
      `INSERT INTO job_last_run (job_key, last_started_at) VALUES ($1, now())
       ON CONFLICT (job_key) DO UPDATE SET last_started_at = now()
       WHERE job_last_run.last_started_at <= now() - ($2::bigint * interval '1 millisecond')`,
      [key, Math.floor(minIntervalMs * CLAIM_TOLERANCE)]
    );
    return (rowCount ?? 0) > 0;
  } catch (err) {
    logger.error("Job claim failed (is migration 097 applied?); running anyway", {
      key,
      error: err instanceof Error ? err.message : String(err),
    });
    return true;
  }
}

async function unlock(client: PoolClient, key: string): Promise<void> {
  await client.query("SELECT pg_advisory_unlock(hashtext($1))", [key]).catch(() => undefined);
}

/**
 * Run `fn` if this node gets the lock for `key`. Returns `{ ran: false }` when another node holds it.
 * Errors from `fn` propagate; the lock is always released.
 */
export async function withJobLock<T>(
  key: JobLockKey,
  fn: () => Promise<T>,
  options: { enabled?: boolean; minIntervalMs?: number } = {}
): Promise<{ ran: true; value: T } | { ran: false }> {
  const enabled = options.enabled ?? config.jobLocks.enabled;
  if (!enabled) {
    return { ran: true, value: await fn() };
  }

  const client = await getPool().connect();
  let broken = false;
  try {
    const { rows } = await client.query<{ locked: boolean }>(
      "SELECT pg_try_advisory_lock(hashtext($1)) AS locked",
      [key]
    );
    if (!rows[0]?.locked) {
      logger.debug("Job skipped: lock held by another node", { key });
      return { ran: false };
    }
    if (options.minIntervalMs && !(await claimSlot(client, key, options.minIntervalMs))) {
      logger.debug("Job skipped: another node ran it this interval", { key });
      await unlock(client, key);
      return { ran: false };
    }
    try {
      return { ran: true, value: await fn() };
    } finally {
      try {
        await client.query("SELECT pg_advisory_unlock(hashtext($1))", [key]);
      } catch (err) {
        // Connection is bad: destroy it so Postgres drops the session lock.
        broken = true;
        logger.warn("Advisory unlock failed; discarding connection", {
          key,
          error: err instanceof Error ? err.message : String(err),
        });
      }
    }
  } finally {
    client.release(broken ? true : undefined);
  }
}
