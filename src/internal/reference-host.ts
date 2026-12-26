import type { ReferenceHost } from "../runtime/index.js";

/** Tool-only capability: declaration imports never load this module or Node fs. */
export async function createReferenceHost(): Promise<ReferenceHost> {
  const { createNodeHost, publishFile } = await import("./node-host.js");
  const host = await createNodeHost();
  return { files: { ...host.files, async replace(path, data, signal) {
    signal.throwIfAborted();
    const snapshot = new Uint8Array(data);
    const fs = await import("node:fs/promises");
    const paths = await import("node:path");
    const info = await fs.lstat(path);
    if (!info.isFile()) throw new TypeError("Reference target must be a regular file, not a symlink.");
    const mode = info.mode & 0o777;
    await publishFile(paths.dirname(path), snapshot, mode, async candidate => {
      signal.throwIfAborted();
      await fs.rename(candidate, path);
    });
  } } };
}
