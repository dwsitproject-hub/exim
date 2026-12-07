/**
 * Backend entry: load config, connect DB, create app, start server, start PO polling if enabled.
 */

import type { Server } from "http";
import { config } from "./config/index.js";
import { enforceSecrets } from "./shared/secret-check.js";
import { markShuttingDown } from "./shared/shutdown-state.js";
import { connectDb, closeDb } from "./db/index.js";
import { initPoItemUnitRegistry } from "./shared/po-item-unit-registry.js";
import { createApp } from "./app/index.js";
import { createServer } from "./server.js";
import { logger } from "./utils/logger.js";
import { PoIntakeRepository } from "./modules/po-intake/repositories/po-intake.repository.js";
import { PoIntakeService } from "./modules/po-intake/services/po-intake.service.js";
import { ShipmentPoMappingRepository } from "./modules/shipments/repositories/shipment-po-mapping.repository.js";
import { UserRepository } from "./modules/auth/repositories/user.repository.js";
import {
  createPoApiClient,
  isMockPoSamplesEnabled,
  isSynceraConfigured,
  startPoPolling,
} from "./integration/saaS/index.js";
import { SynceraIntegrationAuditRepository } from "./integration/saaS/syncera-integration-audit.repository.js";
import {
  startShipmentEtaReminderJob,
  stopShipmentEtaReminderJob,
} from "./integration/jobs/shipment-eta-reminder-job.js";
import { startDhmSyncJob, stopDhmSyncJob } from "./integration/jobs/dhm-sync-job.js";
import { createDhmClient, isDhmConfigured } from "./integration/dhm/dhm-client-factory.js";
import { DhmSyncService } from "./integration/dhm/dhm-sync.service.js";
import { DhmWebhookService } from "./integration/dhm/dhm-webhook.service.js";
import { DhmInboundService } from "./integration/dhm/dhm-inbound.service.js";
import { setDhmServices } from "./integration/dhm/dhm-registry.js";

let stopCoupaStagingIntegrationFn: (() => void) | null = null;
let httpServer: Server | null = null;

async function main(): Promise<void> {
  enforceSecrets(logger);
  try {
    await connectDb();
    await initPoItemUnitRegistry();
  } catch (err) {
    logger.error("Database connection failed", { error: String(err) });
    process.exit(1);
  }

  const app = createApp();
  httpServer = await createServer(app);

  if (config.poPolling.enabled) {
    const synceraReady = isSynceraConfigured(config.poPolling);
    if (!synceraReady && !isMockPoSamplesEnabled()) {
      logger.error(
        "PO polling enabled but SAAS_PO_API_BASE_URL, SYNCERA_CLIENT_ID, and SYNCERA_CLIENT_SECRET are required (or set MOCK_PO_SAMPLES=true)"
      );
    } else {
      const repo = new PoIntakeRepository();
      const mappingRepo = new ShipmentPoMappingRepository();
      const service = new PoIntakeService(repo, mappingRepo, new UserRepository());
      const client = createPoApiClient(config.poPolling);
      const auditRepo = new SynceraIntegrationAuditRepository();
      startPoPolling(
        {
          repo,
          service,
          mappingRepo,
          client,
          auditRepo,
          lookbackDays: config.poPolling.lookbackDays,
        },
        config.poPolling.intervalMs
      );
    }
  }

  if (config.etaReminder.enabled) {
    startShipmentEtaReminderJob(config.etaReminder.runHourJakarta, config.etaReminder.runMinuteJakarta);
  }

  if (config.dhm.enabled) {
    if (!isDhmConfigured(config.dhm)) {
      logger.error("DHM_ENABLED=true but DHM_BASE_URL / DHM_PUBLIC_KEY / DHM_PRIVATE_KEY are not all set");
    } else {
      const client = createDhmClient(config.dhm);
      const syncService = new DhmSyncService(client, undefined, config.dhm.syncPageLimit);
      const webhookService = new DhmWebhookService(syncService);
      const inboundService = new DhmInboundService(client);
      setDhmServices({ client, syncService, webhookService, inboundService });
      startDhmSyncJob(syncService, config.dhm.syncIntervalMs);
    }
  }

  if (config.coupa.enabled) {
    const coupaModulePath = "./integration/coupa/index.js";
    const coupaModule = (await import(coupaModulePath)) as {
      CoupaPoApiClient: {
        fromConfig: (args: {
          baseUrl: string;
          issuedListPathOrUrl: string;
          accessToken?: string;
          clientId?: string;
          clientSecret?: string;
          oauthTokenUrl?: string;
          oauthScope?: string;
          requestTimeoutMs?: number;
        }) => unknown;
      };
      PurchaseOrderStagingRepository: new () => unknown;
      startCoupaStagingIntegration: (
        args: { stagingRepo: unknown; poRepo: PoIntakeRepository; coupa: unknown },
        options: { ingestMs: number; processorMs: number }
      ) => void;
      stopCoupaStagingIntegration: () => void;
    };

    const coupa = coupaModule.CoupaPoApiClient.fromConfig({
      baseUrl: config.coupa.baseUrl,
      issuedListPathOrUrl: config.coupa.issuedListPathOrUrl,
      accessToken: config.coupa.accessToken,
      clientId: config.coupa.clientId,
      clientSecret: config.coupa.clientSecret,
      oauthTokenUrl: config.coupa.oauthTokenUrl,
      oauthScope: config.coupa.oauthScope,
      requestTimeoutMs: config.coupa.requestTimeoutMs,
    });
    coupaModule.startCoupaStagingIntegration(
      {
        stagingRepo: new coupaModule.PurchaseOrderStagingRepository(),
        poRepo: new PoIntakeRepository(),
        coupa,
      },
      { ingestMs: config.coupa.ingestIntervalMs, processorMs: config.coupa.processorIntervalMs }
    );
    stopCoupaStagingIntegrationFn = coupaModule.stopCoupaStagingIntegration;
  }
}

main().catch((err) => {
  logger.error("Bootstrap failed", { error: String(err) });
  process.exit(1);
});

/**
 * Graceful stop (rolling release, ALB drain, OS patching): fail /health/ready so the ALB stops sending traffic,
 * stop timers, let in-flight requests finish, close the pool, exit. A timer forces exit if requests hang.
 */
let shutdownStarted = false;

async function shutdown(signal: string): Promise<void> {
  if (shutdownStarted) return;
  shutdownStarted = true;
  markShuttingDown();
  logger.info(`${signal} received, draining`);

  const force = setTimeout(() => {
    logger.error("Shutdown timed out, forcing exit", { timeoutMs: config.shutdownTimeoutMs });
    process.exit(1);
  }, config.shutdownTimeoutMs);
  force.unref();

  try {
    const { stopPoPolling } = await import("./integration/saaS/index.js");
    stopPoPolling();
    stopShipmentEtaReminderJob();
    stopDhmSyncJob();
    stopCoupaStagingIntegrationFn?.();

    if (httpServer) {
      const server = httpServer;
      await new Promise<void>((resolve) => {
        server.close(() => resolve());
        // Drop idle keep-alive connections so close() can complete; busy ones finish their request.
        server.closeIdleConnections?.();
      });
    }
    await closeDb();
    process.exit(0);
  } catch (err) {
    logger.error("Shutdown failed", { error: err instanceof Error ? err.message : String(err) });
    process.exit(1);
  }
}

process.on("SIGTERM", () => void shutdown("SIGTERM"));
process.on("SIGINT", () => void shutdown("SIGINT"));
