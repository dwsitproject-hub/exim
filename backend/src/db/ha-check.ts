/**
 * HA self-check, run inside the app image against the pilot/staging DB:
 *   npm run ha-check        (dev, tsx)
 *   npm run ha-check:prod   (image, node dist)
 * Exits 1 if any check fails. Safe to run repeatedly; it only takes and releases advisory locks.
 */

import "./load-env.js";
import { getPool, closeDb } from "./index.js";
import { withJobLock, JOB_LOCK_KEYS } from "../shared/job-lock.js";
import { checkStorageMount } from "../shared/storage/mount-check.js";

type Result = { name: string; ok: boolean; detail?: string };
const results: Result[] = [];

async function check(name: string, fn: () => Promise<string | void>): Promise<void> {
  try {
    const detail = await fn();
    results.push({ name, ok: true, detail: detail || undefined });
  } catch (err) {
    results.push({ name, ok: false, detail: err instanceof Error ? err.message : String(err) });
  }
}

function assert(cond: unknown, msg: string): void {
  if (!cond) throw new Error(msg);
}

async function main(): Promise<void> {
  const pool = getPool();

  await check("database reachable", async () => {
    const { rows } = await pool.query("SELECT 1 AS ok");
    assert(rows[0]?.ok === 1, "SELECT 1 failed");
  });

  await check("job lock: only one node runs a tick", async () => {
    let inner: { ran: boolean } | null = null;
    const outer = await withJobLock(
      JOB_LOCK_KEYS.dhmSync,
      async () => {
        // A second "node" (another connection) tries the same lock while the first holds it.
        inner = await withJobLock(JOB_LOCK_KEYS.dhmSync, async () => "second", { enabled: true });
        return "first";
      },
      { enabled: true }
    );
    assert(outer.ran, "first caller did not get the lock");
    assert(inner && !(inner as { ran: boolean }).ran, "second caller ran while the lock was held");
  });

  await check("job lock: released after the tick", async () => {
    const again = await withJobLock(JOB_LOCK_KEYS.dhmSync, async () => "ok", { enabled: true });
    assert(again.ran, "lock was not released");
  });

  await check("job lock: released when the job throws", async () => {
    await withJobLock(JOB_LOCK_KEYS.dhmSync, async () => {
      throw new Error("boom");
    }, { enabled: true }).catch(() => undefined);
    const again = await withJobLock(JOB_LOCK_KEYS.dhmSync, async () => "ok", { enabled: true });
    assert(again.ran, "lock stuck after a failed job");
  });

  await check("job lock: disabled flag runs the job", async () => {
    const r = await withJobLock(JOB_LOCK_KEYS.poPolling, async () => 1, { enabled: false });
    assert(r.ran, "job did not run with locks disabled");
  });

  await check("interval jobs run once per interval across nodes", async () => {
    await pool.query("DELETE FROM job_last_run WHERE job_key = $1", [JOB_LOCK_KEYS.coupaIngest]);
    const first = await withJobLock(JOB_LOCK_KEYS.coupaIngest, async () => 1, { enabled: true, minIntervalMs: 1000 });
    const second = await withJobLock(JOB_LOCK_KEYS.coupaIngest, async () => 2, { enabled: true, minIntervalMs: 1000 });
    assert(first.ran, "first node did not run");
    assert(!second.ran, "second node ran inside the same interval");
    await new Promise((r) => setTimeout(r, 900)); // > 80% of the interval
    const third = await withJobLock(JOB_LOCK_KEYS.coupaIngest, async () => 3, { enabled: true, minIntervalMs: 1000 });
    assert(third.ran, "job did not run again in the next interval");
    await pool.query("DELETE FROM job_last_run WHERE job_key = $1", [JOB_LOCK_KEYS.coupaIngest]);
  });

  await check("migration lock is exclusive", async () => {
    const a = await pool.connect();
    const b = await pool.connect();
    try {
      const k = JOB_LOCK_KEYS.migrations;
      await a.query("SELECT pg_advisory_lock(hashtext($1))", [k]);
      const { rows } = await b.query("SELECT pg_try_advisory_lock(hashtext($1)) AS got", [k]);
      assert(rows[0]?.got === false, "second session got the migration lock");
      await a.query("SELECT pg_advisory_unlock(hashtext($1))", [k]);
    } finally {
      a.release();
      b.release();
    }
  });

  await check("pool survives killed DB sessions", async () => {
    // Terminate this app's idle backends (not the current one), then query again: must reconnect.
    await pool.query(
      `SELECT pg_terminate_backend(pid) FROM pg_stat_activity
       WHERE datname = current_database() AND pid <> pg_backend_pid() AND usename = current_user`
    );
    await new Promise((r) => setTimeout(r, 300));
    const { rows } = await pool.query("SELECT 1 AS ok");
    assert(rows[0]?.ok === 1, "query failed after session kill");
  });

  await check("storage mount (when STORAGE_REQUIRE_MOUNT=true)", async () => {
    const m = await checkStorageMount();
    assert(m.ok, m.ok ? "" : m.reason);
  });

  let failed = 0;
  for (const r of results) {
    if (!r.ok) failed++;
    console.log(`${r.ok ? "PASS" : "FAIL"}  ${r.name}${r.detail ? `  (${r.detail})` : ""}`);
  }
  console.log(`\n${results.length - failed}/${results.length} checks passed`);
  await closeDb();
  process.exit(failed === 0 ? 0 : 1);
}

main().catch((err) => {
  console.error("ha-check crashed:", err);
  process.exit(1);
});
