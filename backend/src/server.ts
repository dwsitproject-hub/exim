/**
 * HTTP server: bind and listen. Called from index after DB connect.
 */

import type { Server } from "http";
import type { Application } from "express";
import { config } from "./config/index.js";
import { logger } from "./utils/logger.js";

export function createServer(app: Application): Promise<Server> {
  return new Promise((resolve) => {
    const server = app.listen(config.port, () => {
      logger.info("Server listening", { port: config.port, nodeEnv: config.nodeEnv });
      logger.info("PO PDF Claude", {
        enabled: config.poPdfClaude.enabled,
        api_key_configured: Boolean(config.poPdfClaude.apiKey),
        model: config.poPdfClaude.model,
      });
      resolve(server);
    });
    // Keep-alive must outlast the ALB idle timeout (75 s) so the ALB never reuses a connection we already
    // closed (that shows up as a failed POST). Override with SERVER_KEEPALIVE_MS if the ALB setting changes.
    const keepAliveMs = Number(process.env.SERVER_KEEPALIVE_MS) || 80_000;
    server.keepAliveTimeout = keepAliveMs;
    server.headersTimeout = keepAliveMs + 1_000;
    server.on("error", (err) => {
      logger.error("Server error", { error: String(err) });
      process.exitCode = 1;
    });
  });
}
