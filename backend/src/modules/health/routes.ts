/**
 * Health check routes (no business logic).
 */

import { Router } from "express";
import { getHealth, getLive, getReady } from "./healthController.js";

export const healthRoutes = Router();
healthRoutes.get("/", getHealth);
healthRoutes.get("/live", getLive);
healthRoutes.get("/ready", getReady);
