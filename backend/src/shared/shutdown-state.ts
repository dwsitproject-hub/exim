/** Process-wide flag: set when SIGTERM/SIGINT arrives so /health/ready can fail and the ALB drains this node. */

let shuttingDown = false;

export function markShuttingDown(): void {
  shuttingDown = true;
}

export function isShuttingDown(): boolean {
  return shuttingDown;
}
