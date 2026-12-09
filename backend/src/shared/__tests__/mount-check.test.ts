import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { fsTypeForPath, isNetworkFs } from "../storage/mount-check.js";

const info = [
  "36 1 0:32 / / rw,relatime - overlay overlay rw",
  "40 36 0:40 / /proc rw - proc proc rw",
  "50 36 0:50 / /mnt/synology/EXIM/Import rw,relatime - cifs //172.30.1.94/APPs/dev/EOS-PILOT rw,vers=3.0",
  "51 36 8:1 /srv/x /mnt/synology/EXIM/Drafts rw,relatime - ext4 /dev/sda1 rw",
  "52 36 0:52 / /mnt/with\\040space rw - nfs4 srv:/x rw",
].join("\n");

describe("mount check", () => {
  it("finds the file system of the mount holding a path", () => {
    assert.equal(fsTypeForPath(info, "/mnt/synology/EXIM/Import"), "cifs");
    assert.equal(fsTypeForPath(info, "/mnt/synology/EXIM/Import/sub/dir"), "cifs");
    assert.equal(fsTypeForPath(info, "/mnt/synology/EXIM/Drafts"), "ext4");
    assert.equal(fsTypeForPath(info, "/app/data"), "overlay");
    assert.equal(fsTypeForPath(info, "/mnt/with space/a"), "nfs4");
  });
  it("does not match a sibling that only shares a name prefix", () => {
    assert.equal(fsTypeForPath(info, "/mnt/synology/EXIM/ImportOld"), "overlay");
  });
  it("accepts network types only", () => {
    for (const t of ["cifs", "smb3", "nfs4"]) assert.equal(isNetworkFs(t), true);
    for (const t of ["ext4", "overlay", "tmpfs", null]) assert.equal(isNetworkFs(t), false);
  });
});
