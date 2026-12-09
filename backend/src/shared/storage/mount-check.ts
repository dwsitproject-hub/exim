/**
 * HA: verify the shared (Synology) mount is really attached before reporting ready.
 *
 * With STORAGE_REQUIRE_MOUNT=false (default) this always passes, so today's behaviour is unchanged.
 * With true, a marker file (STORAGE_MOUNT_MARKER, default ".eos-mount") must exist in BOTH the filing root
 * and the draft root. Create it once on the NAS folders. An unmounted path is an empty directory, so the
 * marker is missing and the node stays out of the ALB instead of silently writing files to local disk.
 *
 * With STORAGE_REQUIRE_NETWORK_FS=true the roots must also sit on a network file system (cifs, smb3, nfs...),
 * so a local folder that merely contains the marker is rejected. The type found is reported as `files`.
 */

import { access, constants, readFile } from "fs/promises";
import { join, posix } from "path";
import { config } from "../../config/index.js";

export type MountCheck = { ok: true; files?: string } | { ok: false; reason: string; files?: string };

const NETWORK_FS = /^(cifs|smb|smb2|smb3|smbfs|nfs|nfs3|nfs4|fuse\.sshfs|fuse\.rclone|ceph|glusterfs|9p)$/i;

/** Decode the octal escapes (\040 for a space) that /proc/self/mountinfo uses in paths. */
function unescapeMountPath(p: string): string {
  return p.replace(/\\([0-7]{3})/g, (_m, oct: string) => String.fromCharCode(parseInt(oct, 8)));
}

/**
 * File system type of the mount that holds `path`, from the text of /proc/self/mountinfo: the longest mount point
 * that is a prefix of the path wins. Returns null when nothing matches.
 */
export function fsTypeForPath(mountinfo: string, path: string): string | null {
  const target = posix.resolve(path);
  let best: { len: number; type: string } | null = null;
  for (const line of mountinfo.split("\n")) {
    const dash = line.indexOf(" - ");
    if (dash < 0) continue;
    const left = line.slice(0, dash).split(" ");
    const mountPoint = left[4] ? unescapeMountPath(left[4]) : "";
    const type = line.slice(dash + 3).split(" ")[0];
    if (!mountPoint || !type) continue;
    const mp = mountPoint === "/" ? "/" :mountPoint.replace(/\/+$/, "");
    const inside = mp === "/" || target === mp || target.startsWith(mp + "/");
    if (inside && (!best || mp.length >= best.len)) best = { len: mp.length, type };
  }
  return best?.type ?? null;
}

export function isNetworkFs(type: string | null): boolean {
  return type !== null && NETWORK_FS.test(type);
}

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
  if (!config.storage.requireNetworkFs) return { ok: true };

  let info: string;
  try {
    info = await readFile("/proc/self/mountinfo", "utf-8");
  } catch {
    return { ok: false, reason: "cannot read /proc/self/mountinfo to verify the network mount" };
  }
  const types: string[] = [];
  for (const [name, root] of roots) {
    const type = fsTypeForPath(info, root);
    types.push(type ?? "unknown");
    if (!isNetworkFs(type)) return { ok: false, reason: `${name} is on '${type ?? "unknown"}', not a network share`, files: type ?? "unknown" };
  }
  return { ok: true, files: types[0] };
}
