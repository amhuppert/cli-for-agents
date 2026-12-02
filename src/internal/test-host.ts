import type { Brand } from "./brand.js";
import type { HostCall, TestHost } from "../testing/index.js";
import { checkDuration, checkLimit, collisionError, hashBytes, overflow, sameBytes } from "./host.js";

function fileError(code: "ENOENT" | "ENOTDIR" | "EISDIR" | "EEXIST"): Error {
  return Object.assign(new Error(code), { code });
}

export function makeTestHost(options: {
  readonly files?: Readonly<Record<string, string | Uint8Array>>;
  readonly directories?: readonly string[];
  readonly stdin?: string;
  readonly now?: number;
} = {}): TestHost {
  let now = options.now ?? 0;
  if (!Number.isSafeInteger(now)) throw new TypeError("Test clock requires safe integer milliseconds");
  const files = new Map<string, Uint8Array>();
  const directories = new Set(["/"]);
  const calls: HostCall[] = [];
  let stdin = new TextEncoder().encode(options.stdin ?? "");
  const waits: { deadline: number; order: number; wake: () => void }[] = [];
  let order = 0;
  function record(call: HostCall): void { calls.push(Object.freeze(call)); }
  // Virtual paths use a stable POSIX root, independent of the runner's cwd.
  function canonical(input: string): string {
    if (typeof input !== "string" || input.includes("\0")) throw new TypeError("Invalid host path");
    const parts: string[] = [];
    let directoryOnly = false;
    for (const part of input.split("/")) {
      if (files.has(`/${parts.join("/")}`)) throw fileError("ENOTDIR");
      directoryOnly = !part || part === "." || part === "..";
      if (!part || part === ".") continue;
      if (part === "..") parts.pop();
      else parts.push(part);
    }
    const path = `/${parts.join("/")}`;
    return directoryOnly && !directories.has(path) ? path + "/" : path;
  }
  function parent(path: string): string { return path.slice(0, path.lastIndexOf("/")) || "/"; }
  function encoded(data: string | Uint8Array): Uint8Array {
    if (typeof data === "string") return new TextEncoder().encode(data);
    if (!(data instanceof Uint8Array)) throw new TypeError("Expected file bytes or text");
    return new Uint8Array(data);
  }
  // Parents are added without checking files, so callers first rule out file ancestors.
  function addDirectory(path: string): void {
    for (let current = path; !directories.has(current); current = parent(current)) directories.add(current);
  }
  const seeded = options.directories ?? [];
  if (!Array.isArray(seeded)) throw new TypeError("Expected directory fixture paths");
  // Directories precede files, so a file fixture cannot hide a directory collision.
  for (const input of seeded) addDirectory(canonical(input).replace(/(?<=.)\/$/, ""));
  for (const [input, value] of Object.entries(options.files ?? {})) {
    const path = canonical(input);
    if (path.endsWith("/")) throw fileError("EISDIR");
    if (directories.has(path) || files.has(path)) throw collisionError();
    files.set(path, encoded(value));
    addDirectory(parent(path));
  }
  function bounded(data: Uint8Array, limit: number): Uint8Array {
    if (data.length > limit) throw overflow();
    return new Uint8Array(data);
  }
  const host: Omit<TestHost, keyof Brand<"TestHost">> = {
    get calls(): readonly HostCall[] { return Object.freeze([...calls]); },
    filesSnapshot(): Readonly<Record<string, Uint8Array>> {
      return Object.freeze(Object.fromEntries([...files].map(([path, data]) => [path, new Uint8Array(data)])));
    },
    files: {
      async read(input: string, limit: number, signal: AbortSignal) {
        record({ kind: "read", path: input });
        checkLimit(limit);
        signal.throwIfAborted();
        const path = canonical(input);
        const data = files.get(path);
        if (!data) throw fileError(directories.has(path) ? "EISDIR" : "ENOENT");
        return bounded(data, limit);
      },
      async readStdin(limit: number, signal: AbortSignal) {
        record({ kind: "stdin" });
        checkLimit(limit);
        signal.throwIfAborted();
        const data = stdin;
        stdin = new Uint8Array();
        return bounded(data, limit);
      },
      async canonicalPath(input: string) { record({ kind: "canonicalPath", path: input }); return canonical(input); },
      async kind(input: string): Promise<"file" | "directory" | "missing"> {
        record({ kind: "kind", path: input });
        const path = canonical(input);
        return files.has(path) ? "file" : directories.has(path) ? "directory" : "missing";
      },
      async writeAtomic(input: string, data: Uint8Array, collision: "reuse-identical-or-refuse" | "replace") {
        record({ kind: "write", path: input });
        if (collision !== "reuse-identical-or-refuse" && collision !== "replace") throw new TypeError("Unsupported collision policy");
        if (!(data instanceof Uint8Array)) throw new TypeError("Expected file bytes");
        const snapshot = new Uint8Array(data);
        const path = canonical(input);
        if (path.endsWith("/")) throw fileError("EISDIR");
        if (!directories.has(parent(path))) throw fileError("ENOENT");
        if (collision === "replace") {
          if (directories.has(path)) throw fileError("EISDIR");
          files.set(path, snapshot);
          return;
        }
        if (directories.has(path)) throw collisionError();
        const existing = files.get(path);
        if (existing && !sameBytes(existing, snapshot)) throw collisionError();
        if (!existing) files.set(path, snapshot);
      },
      async ensureDirectory(input: string, signal: AbortSignal) {
        record({ kind: "ensureDirectory", path: input });
        signal.throwIfAborted();
        // Canonicalization refuses a file ancestor with ENOTDIR before any creation.
        const path = canonical(input).replace(/(?<=.)\/$/, "");
        if (files.has(path)) throw fileError("EEXIST");
        addDirectory(path);
        signal.throwIfAborted();
      },
    },
    now() { record({ kind: "clock" }); return now; },
    sleep(duration: Parameters<TestHost["sleep"]>[0], signal: AbortSignal): Promise<void> {
      record({ kind: "sleep", duration });
      return new Promise<void>((resolve, reject) => {
        checkDuration(duration);
        signal.throwIfAborted();
        const deadline = now + duration;
        if (!Number.isSafeInteger(deadline)) throw new TypeError("Test sleep deadline exceeds safe integer range");
        function remove(): void {
          const index = waits.indexOf(wait);
          if (index !== -1) waits.splice(index, 1);
          signal.removeEventListener("abort", aborted);
        }
        function aborted(): void { remove(); reject(signal.reason); }
        const wait = { deadline, order: order++, wake() { remove(); resolve(); } };
        waits.push(wait);
        signal.addEventListener("abort", aborted, { once: true });
        if (signal.aborted) aborted();
      });
    },
    advance(duration: number) {
      checkDuration(duration);
      const target = now + duration;
      if (!Number.isSafeInteger(target)) throw new TypeError("Test clock exceeds safe integer range");
      now = target;
      for (const wait of [...waits].sort((a, b) => a.deadline - b.deadline || a.order - b.order)) {
        if (wait.deadline <= now) wait.wake();
      }
    },
    async sha256(data: Uint8Array) { record({ kind: "sha256" }); return hashBytes(data); },
  };
  // This owner establishes the TestHost brand after constructing all capabilities.
  return host as TestHost;
}
