/**
 * Health controller: parse request, return response only.
 *
 * - getHealth: legacy status (always 200), unchanged for existing monitors.
 * - getLive:   process is up. For restart decisions. Never touches dependencies.
 * - getReady:  dependencies reachable (DB, storage mount). 503 when not, or once shutdown has begun, so the
 *              ALB stops sending traffic to this node.
 */

import type { Request, Response } from "express";
import { sendSuccess } from "../../shared/response.js";
import { getPool } from "../../db/index.js";
import { checkStorageMount } from "../../shared/storage/mount-check.js";
import { isShuttingDown } from "../../shared/shutdown-state.js";

async function checkDatabase(): Promise<boolean> {
  try {
    const client = await getPool().connect();
    try {
      await client.query("SELECT 1");
      return true;
    } finally {
      client.release();
    }
  } catch {
    return false;
  }
}

export async function getHealth(_req: Request, res: Response): Promise<void> {
  const dbOk = await checkDatabase();
  sendSuccess(res, {
    status: "ok",
    database: dbOk ? "connected" : "disconnected",
    timestamp: new Date().toISOString(),
  });
}

export function getLive(_req: Request, res: Response): void {
  sendSuccess(res, { status: "live", timestamp: new Date().toISOString() });
}

export async function getReady(_req: Request, res: Response): Promise<void> {
  if (isShuttingDown()) {
    res.status(503).json({ success: false, data: { status: "shutting_down" } });
    return;
  }
  const [dbOk, storage] = await Promise.all([checkDatabase(), checkStorageMount()]);
  const ready = dbOk && storage.ok;
  const body = {
    status: ready ? "ready" : "not_ready",
    database: dbOk ? "connected" : "disconnected",
    storage: storage.ok ? "ok" : storage.reason,
    ...(storage.files ? { files: storage.files } : {}),
    timestamp: new Date().toISOString(),
  };
  if (ready) {
    sendSuccess(res, body);
  } else {
    res.status(503).json({ success: false, data: body });
  }
}
