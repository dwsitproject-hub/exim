/**
 * HA: verify the shared (Synology) mount is really attached before reporting ready.
 *
 * With STORAGE_REQUIRE_MOUNT=false (default) this always passes, so today's behaviour is unchanged.
 * With true, a marker file (STORAGE_MOUNT_MARKER, default ".eos-mount") must exist in BOTH the filing root
 * and the draft root. Create it once on the NAS folders. An unmounted path is an empty directory, so the
 * marker is missing and the node stays out of the ALB instead of silently writing files to local disk.
 */

import { access, constants } from "fs/promises";
import { join } from "path";
import { config } from "../../config/index.js";

export type MountCheck = { ok: true } | { ok: false; reason: string };

export async function checkStorageMount(): Promise<MountCheck> {
  if (!config.storage.requireMount) return { ok: true };
  const roots = [
    ["storage", config.storage.localPath],
    ["drafts", config.storage.draftLocalPath],
  ] as const;
  for (const [name, root] of roots) {
    try {
      await access(join(root, config.storage.mountMarker), constants.R_OK);
    } catch {
      return { ok: false, reason: `${name} mount missing` };
    }
  }
  return { ok: true };
}
