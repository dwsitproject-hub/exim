/**
 * Database connection setup (PostgreSQL).
 * Migration-ready: run migrations separately via npm run migrate.
 */

import { readFileSync } from "fs";
import pg from "pg";
import { config } from "../config/index.js";
import { logger } from "../utils/logger.js";
import { resolvePoolSslOptions, type PoolSslOptions } from "./pool-ssl.js";

const { Pool } = pg;

let pool: pg.Pool | null = null;

export function resolvePoolSsl(): PoolSslOptions {
  const caPath = config.database.sslCaPath;
  return resolvePoolSslOptions({
    url: config.database.url,
    ssl: config.database.ssl,
    sslRejectUnauthorized: config.database.sslRejectUnauthorized,
    ca: caPath && config.database.ssl !== false ? readFileSync(caPath, "utf-8") : undefined,
  });
}

export function getPool(): pg.Pool {
  if (!pool) {
    const ssl = resolvePoolSsl();
    pool = new Pool({
      connectionString: config.database.url,
      max: config.database.poolMax,
      idleTimeoutMillis: 30000,
      connectionTimeoutMillis: 10000,
      ...(ssl === false ? {} : { ssl }),
    });
    // An idle client can error (RDS failover, dropped session). Without this handler Node treats it as an
    // unhandled 'error' event and the process exits. The pool discards the broken client and reconnects.
    pool.on("error", (err) => {
      logger.error("Postgres idle client error", { error: err.message });
    });
  }
  return pool;
}

export async function connectDb(): Promise<pg.Pool> {
  const p = getPool();
  const client = await p.connect();
  try {
    await client.query("SELECT 1");
  } finally {
    client.release();
  }
  return p;
}

export async function closeDb(): Promise<void> {
  if (pool) {
    await pool.end();
    pool = null;
  }
}
