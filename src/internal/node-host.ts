import type { Readable } from "node:stream";
import type { Host } from "../runtime/index.js";
import { checkDuration, checkLimit, collisionError, fileError, hasCode, hashBytes, overflow, sameBytes } from "./host.js";

function readStream(stream: Readable, limit: number, signal: AbortSignal, owned: boolean): Promise<Uint8Array> {
  return new Promise((resolve, reject) => {
    const chunks: Uint8Array[] = [];
    let length = 0;
    let settled = false;
    let complete: (() => void) | undefined;
    function finish(error?: unknown): void {
      if (settled) return;
      settled = true;
      stream.pause();
      stream.removeListener("data", data);
      stream.removeListener("end", end);
      signal.removeEventListener("abort", aborted);
      complete = () => {
        if (error !== undefined) { reject(error); return; }
        const result = new Uint8Array(length);
        let offset = 0;
        for (const chunk of chunks) { result.set(chunk, offset); offset += chunk.length; }
        resolve(result);
      };
      if (owned) {
        // Opening can still fail after abort. Retain the error listener until
        // close and settle only once the owned file descriptor has closed.
        stream.destroy();
      } else {
        stream.removeListener("error", failed);
        stream.removeListener("close", closed);
        complete();
      }
    }

    function data(chunk: Uint8Array): void {
      if (!(chunk instanceof Uint8Array)) { finish(new TypeError("Host input must supply raw bytes")); return; }
      if (chunk.length > limit - length) { finish(overflow()); return; }
      chunks.push(new Uint8Array(chunk));
      length += chunk.length;
    }
    function end(): void { finish(); }
    function failed(error: Error): void { finish(error); }
    function closed(): void {
      if (!settled) finish(new Error("Input closed before end"));
      stream.removeListener("error", failed);
      stream.removeListener("close", closed);
      complete?.();
    }
    function aborted(): void { finish(signal.reason); }
    stream.on("error", failed);
    stream.on("end", end);
    stream.on("close", closed);
    signal.addEventListener("abort", aborted, { once: true });
    if (signal.aborted) { aborted(); return; }
    if (stream.readableEnded) { end(); return; }
    if (stream.destroyed) { closed(); return; }
    stream.on("data", data);
    stream.resume();
  });
}

/** Stage only in an existing parent. The exclusive descriptor stays private
 * through writing, including when a reference document has a wider final mode. */
export async function publishFile(parent: string, data: Uint8Array, mode: number, publish: (staged: string) => Promise<void>): Promise<void> {
  const fs = await import("node:fs/promises");
  const path = await import("node:path");
  const staging = await fs.mkdtemp(path.join(await fs.realpath(parent), ".agent-cli-"));
  try {
    const staged = path.join(staging, "content");
    const handle = await fs.open(staged, "wx", 0o600);
    try {
      await handle.writeFile(data);
      await handle.chmod(mode);
      await handle.sync();
    } catch (error) {
      await handle.close().catch(() => {});
      throw error;
    }
    await handle.close();
    await publish(staged);
    const directory = await fs.open(parent, "r");
    try { await directory.sync(); } finally { await directory.close().catch(() => {}); }
  } finally {
    await fs.rm(staging, { recursive: true, force: true }).catch(() => {});
  }
}

export async function createNodeHost(): Promise<Host> {
  const [fs, streams, path, process] = await Promise.all([
    import("node:fs/promises"), import("node:fs"), import("node:path"), import("node:process"),
  ]);
  async function canonicalPath(input: string): Promise<string> {
    if (!input) throw fileError("ENOENT", input);
    let current = path.isAbsolute(input) ? path.parse(input).root : process.cwd();
    const remaining = input.split(path.sep).reverse();
    // A later ".." can cancel a missing component without a filesystem lookup.
    const pending: string[] = [];
    let links = 0;
    let directoryOnly = false;
    while (remaining.length) {
      const part = remaining.pop()!;
      directoryOnly = !part || part === "." || part === "..";
      if (!part || part === ".") continue;
      if (part === "..") {
        if (pending.length) pending.pop();
        else current = path.dirname(current);
        continue;
      }
      if (pending.length) { pending.push(part); continue; }
      const candidate = path.join(current, part);
      let info;
      try { info = await fs.lstat(candidate); }
      catch (error) {
        if (!hasCode(error, "ENOENT")) throw error;
        pending.push(part);
        continue;
      }
      if (info.isSymbolicLink()) {
        if (++links > 40) throw fileError("ELOOP", candidate);
        const target = await fs.readlink(candidate);
        if (path.isAbsolute(target)) current = path.parse(target).root;
        remaining.push(...target.split(path.sep).reverse());
      } else {
        if (remaining.length && !info.isDirectory()) throw fileError("ENOTDIR", (await fs.realpath(candidate)) + "/.");
        current = candidate;
      }
    }
    const base = await fs.realpath(current);
    if (!pending.length) return base;
    return path.join(base, pending.join(path.sep)) + (directoryOnly ? path.sep : "");
  }
  async function read(input: string, limit: number, signal: AbortSignal): Promise<Uint8Array> {
    checkLimit(limit);
    signal.throwIfAborted();
    let handle: Awaited<ReturnType<typeof fs.open>> | undefined;
    try {
      // Nonblocking open also lets us reject FIFOs without waiting for a writer.
      // Inspect the opened descriptor, so a path swap cannot bypass this check.
      handle = await fs.open(input, streams.constants.O_RDONLY | streams.constants.O_NONBLOCK);
      signal.throwIfAborted();
      const info = await handle.stat();
      if (info.isDirectory()) throw fileError("EISDIR", input);
      if (!info.isFile()) throw Object.assign(new Error("Bounded file input requires a regular file"), { code: "EINVAL" });
      if (info.size > limit) throw overflow();
      signal.throwIfAborted();
      return await readStream(handle.createReadStream({ highWaterMark: Math.min(65536, limit + 1) }), limit, signal, true);
    } catch (error) {
      signal.throwIfAborted();
      throw error;
    } finally { await handle?.close(); }
  }
  return {
    files: {
      read,
      async readStdin(limit, signal) {
        checkLimit(limit);
        signal.throwIfAborted();
        return readStream(process.stdin, limit, signal, false);
      },
      canonicalPath,
      async kind(input) {
        try {
          const info = await fs.stat(input);
          if (info.isFile()) return "file";
          if (info.isDirectory()) return "directory";
          throw new Error("Unsupported filesystem entry kind");
        } catch (error) {
          if (hasCode(error, "ENOENT")) return "missing";
          throw error;
        }
      },
      async writeAtomic(input, data, collision) {
        if (collision !== "reuse-identical-or-refuse" && collision !== "replace") throw new TypeError("Unsupported collision policy");
        if (input.endsWith(path.sep)) throw fileError("EISDIR", input);
        const snapshot = new Uint8Array(data);
        const parent = path.dirname(input);
        if (!(await fs.stat(parent)).isDirectory()) throw fileError("ENOTDIR", parent);
        if (collision === "replace") {
          const existing = await fs.lstat(input).catch(error => { if (!hasCode(error, "ENOENT")) throw error; });
          if (existing && existing.isDirectory()) throw fileError("EISDIR", input);
          if (existing && !existing.isFile()) throw collisionError();
          return publishFile(parent, snapshot, 0o600, staged => fs.rename(staged, input));
        }
        await publishFile(parent, snapshot, 0o600, async staged => {
          try { await fs.link(staged, input); }
          catch (error) {
            if (!hasCode(error, "EEXIST")) throw error;
            if (!(await fs.lstat(input)).isFile()) throw collisionError();
            let existing: Uint8Array;
            try { existing = await read(input, snapshot.length, new AbortController().signal); }
            catch (error) { if (error instanceof RangeError) throw collisionError(); throw error; }
            if (!sameBytes(existing, snapshot)) throw collisionError();
          }
        });
      },
      async ensureDirectory(input, signal) {
        signal.throwIfAborted();
        // Recursive mkdir succeeds for directories and refuses files without replacing them.
        await fs.mkdir(input, { recursive: true, mode: 0o700 });
        signal.throwIfAborted();
      },
    },
    now: () => Date.now(),
    async sleep(duration, signal) {
      checkDuration(duration);
      signal.throwIfAborted();
      // Node clamps long timeouts to 1ms; schedule safe chunks instead.
      let remaining: number = duration;
      do {
        const chunk = Math.min(remaining, 2147483647);
        await new Promise<void>((resolve, reject) => {
          const timer = setTimeout(() => { signal.removeEventListener("abort", aborted); resolve(); }, chunk);
          function aborted(): void { clearTimeout(timer); signal.removeEventListener("abort", aborted); reject(signal.reason); }
          signal.addEventListener("abort", aborted, { once: true });
          if (signal.aborted) aborted();
        });
        remaining -= chunk;
        signal.throwIfAborted();
      } while (remaining > 0);
    },
    sha256: hashBytes,
  };
}
