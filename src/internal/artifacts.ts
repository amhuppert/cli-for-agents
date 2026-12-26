import { recordTestDelivery } from "./test-observation.js";
import type { AnyPayload, ArtifactPolicy, ResolvedArtifactPolicy, ArtifactManifest, AnyBinaryArtifactRequest } from "../disclosure.js";
import type { Host, RunResult } from "../runtime/index.js";
import type { AssembledResponse } from "./response.js";
import { attemptResponse, lineBytes, projectOutput, renderResponse, responseSections } from "./response.js";
import type { AnyEnvelope, SecondaryFailure } from "../results.js";
import type { Bytes } from "../values.js";
import { bytes } from "../values.js";
import { decodeWireEnvelope, kernelError, protocolLimits } from "../results.js";
import { assertArtifactBasename, binaryBytes } from "./binary.js";
import { ArtifactCollisionError, hasCode } from "./host.js";
import { assertArtifactMetadata, assertFields, boundedSummary, assertRecord, assertSerializedLimit, assertText, frozenJson } from "./validation.js";
/** Framework-owned policy failure; resolver and host exception text never reaches output. */
export class ArtifactPolicyError extends TypeError {
  constructor(readonly failure: SecondaryFailure) { super(failure.message); }
}
/** Detached app-free policy, or its deferred failure, captured before release.
 * Filesystem work waits until delivery actually needs an artifact. */
export type CapturedArtifactPolicy =
  | { readonly ok: true; readonly policy: ArtifactPolicy; readonly failure?: never }
  | { readonly ok: false; readonly failure: SecondaryFailure; readonly policy?: never };
export function captureArtifactPolicy(value: unknown): CapturedArtifactPolicy {
  try {
    const snapshot = frozenJson(value);
    assertRecord(snapshot);
    assertFields(snapshot, ["directory", "forbiddenRoots"]);
    assertText(snapshot["directory"]);
    const roots = snapshot["forbiddenRoots"];
    if (!Array.isArray(roots)) throw new TypeError("Expected forbidden roots.");
    for (const root of roots) assertText(root);
    return Object.freeze({ ok: true, policy: snapshot as ArtifactPolicy });
  } catch {
    return Object.freeze({ ok: false, failure: Object.freeze({ code: "KERNEL_OUTPUT" as const,
      message: "Artifact policy is invalid; expected a directory path and forbidden root paths." }) });
  }
}
function policyError(cause: string, directory: string): ArtifactPolicyError {
  return new ArtifactPolicyError({ code: "KERNEL_OUTPUT", message: boundedSummary(path => `Artifact directory ${JSON.stringify(path(directory))} ${cause}`,
    `Artifact directory ${cause} Its path exceeds the diagnostic limit.`, protocolLimits.diagnosticSummary, `Artifact directory ${cause}`) });
}
function hostCause(error: unknown): string {
  if (hasCode(error, "ENOTDIR")) return "has an ancestor that is not a directory.";
  if (hasCode(error, "EEXIST")) return "is a file, not a directory.";
  if (hasCode(error, "EACCES") || hasCode(error, "EPERM")) return "could not be accessed; the OS denied permission.";
  if (hasCode(error, "ENOSPC")) return "could not be created; the filesystem has no space.";
  return "could not be created or inspected; check permissions and available space.";
}
/** Canonical spellings of missing directories keep a trailing separator. */
function trimmed(path: string): string { return path.replace(/\/+$/, "") || "/"; }
/** Delivery-time preparation of a captured policy: canonicalize, refuse forbidden
 * containment before creating anything, then ensure only the configured root. */
export async function resolveArtifactPolicy(policy: ArtifactPolicy, host: Host, signal: AbortSignal): Promise<ResolvedArtifactPolicy> {
  const captured = captureArtifactPolicy(policy);
  if (!captured.ok) throw new ArtifactPolicyError(captured.failure);
  const configured = captured.policy.directory;
  const step = async <T>(work: () => Promise<T>, cause: (error: unknown) => string): Promise<T> => {
    signal.throwIfAborted();
    try { return await work(); }
    catch (error) {
      if (signal.aborted) throw error;
      throw policyError(cause(error), configured);
    }
  };
  try {
    const directory = trimmed(await step(() => host.files.canonicalPath(configured),
      error => hasCode(error, "ENOTDIR") ? hostCause(error) : "could not be resolved; check its path and symlinks."));
    const forbiddenRoots = (await step(() => Promise.all(captured.policy.forbiddenRoots.map(root => host.files.canonicalPath(root))),
      () => "could not be checked; a forbidden root could not be resolved.")).map(trimmed);
    if (forbiddenRoots.some(root => within(directory, root))) throw policyError("is inside a forbidden root.", configured);
    let kind = await step(() => host.files.kind(directory), hostCause);
    if (kind === "file") throw policyError("is a file, not a directory.", configured);
    if (kind === "missing") {
      await step(() => host.files.ensureDirectory(directory, signal), hostCause);
      kind = await step(() => host.files.kind(directory), hostCause);
    }
    if (kind !== "directory") throw policyError(hostCause(undefined), configured);
    // Only canonical, validated, detached host data receives the resolved brand.
    const resolved: ArtifactPolicy = { directory, forbiddenRoots };
    return frozenJson(resolved) as ResolvedArtifactPolicy;
  } catch (error) {
    if (error instanceof ArtifactPolicyError || !signal.aborted) throw error;
    throw new ArtifactPolicyError({ code: "KERNEL_CANCELLED", message: "Artifact directory preparation was cancelled." });
  }
}
function within(destination: string, root: string): boolean {
  const normalized = trimmed(root);
  return destination === normalized || destination.startsWith(normalized === "/" ? "/" : normalized + "/");
}
class ArtifactWriteError extends TypeError {}
function artifactWriteError(cause: string, destination: string, directory: string): ArtifactWriteError {
  const bare = `Artifact delivery failed: ${cause}`;
  return new ArtifactWriteError(boundedSummary(
    path => `Artifact delivery failed for ${JSON.stringify(path(destination))} (artifact directory ${JSON.stringify(path(directory))}): ${cause}`,
    `${bare} Destination and artifact directory paths exceed the diagnostic limit.`, protocolLimits.diagnosticSummary, bare));
}
function writeCause(error: unknown, explicit: boolean): string {
  if (hasCode(error, "EISDIR")) return "destination names a directory; name a file inside it.";
  if (error instanceof ArtifactCollisionError) return explicit
    ? "destination exists and is not a regular file; choose another name."
    : "content-addressed name collision: a different file already holds this name; inspect the artifact directory.";
  if (hasCode(error, "EACCES") || hasCode(error, "EPERM")) return "OS denied write access to the destination or its parent.";
  if (hasCode(error, "ENOSPC")) return "filesystem has no space for the artifact.";
  return "filesystem write failed; inspect directory permissions and available space.";
}
/** One bounded writer for automatic spill, explicit out and finite binary exports. */
export async function writeArtifact(request: {
  readonly bytes: Uint8Array;
  readonly format: ArtifactManifest["format"];
  readonly mediaType: string;
  readonly basename: string;
  readonly out?: string;
  readonly reason: ArtifactManifest["reason"];
  readonly contains: ArtifactManifest["contains"];
}, policy: ResolvedArtifactPolicy, host: Host, signal: AbortSignal): Promise<ArtifactManifest> {
  if (!(request.bytes instanceof Uint8Array)) throw new TypeError("Expected finite bytes.");
  const data = new Uint8Array(request.bytes);
  const metadata = frozenJson({ format: request.format, mediaType: request.mediaType, basename: request.basename,
    reason: request.reason, contains: request.contains, ...(request.out !== undefined ? { out: request.out } : {}) });
  assertArtifactBasename(metadata.basename);
  assertArtifactMetadata(metadata);
  if (metadata.out !== undefined) assertText(metadata.out);
  signal.throwIfAborted();
  const hash = await host.sha256(new Uint8Array(data));
  if (!/^[a-f0-9]{64}$/.test(hash)) throw new TypeError("Invalid host SHA256 digest.");
  const path = await import("node:path");
  const target = metadata.out === undefined ? path.join(policy.directory, `${hash}-${metadata.basename}`)
    : path.isAbsolute(metadata.out) ? metadata.out : `${policy.directory}${path.sep}${metadata.out}`;
  let destination: string;
  try { destination = await host.files.canonicalPath(target); }
  catch { throw artifactWriteError("destination path could not be resolved.", path.resolve(target), policy.directory); }
  if (!within(destination, policy.directory) || destination === policy.directory) throw artifactWriteError(
    "destination is outside the artifact directory. --out writes only inside it, so an export can never replace a project file; pass a bare filename or a path under that directory.", destination, policy.directory);
  if (policy.forbiddenRoots.some(root => within(destination, root))) throw artifactWriteError(
    "destination is inside a forbidden root, which keeps exports out of application data; choose another path inside the artifact directory.", destination, policy.directory);
  let parentKind: Awaited<ReturnType<Host["files"]["kind"]>>;
  try { parentKind = await host.files.kind(path.dirname(destination)); }
  catch { throw artifactWriteError("parent directory could not be inspected; check access permissions.", destination, policy.directory); }
  if (parentKind !== "directory") throw artifactWriteError(
    "parent directory does not exist; create it or pass a bare filename to --out.", destination, policy.directory);
  const explicit = metadata.out !== undefined;
  if (explicit && /^[0-9a-f]{64}-/.test(path.basename(destination))) throw artifactWriteError(
    "destination is a content-addressed artifact that an earlier receipt describes; choose another name.", destination, policy.directory);
  try { assertText(destination); }
  catch { throw artifactWriteError("destination path contains characters a receipt cannot report; choose another name.", destination, policy.directory); }
  const manifest = { path: destination, format: metadata.format, mediaType: metadata.mediaType,
    bytes: bytes(data.byteLength), sha256: hash, reason: metadata.reason, contains: metadata.contains };
  // Refuse an unreportable path before publishing anything.
  try { assertSerializedLimit(manifest, protocolLimits.manifest); }
  catch { throw artifactWriteError("artifact manifest exceeds its protocol byte limit.", destination, policy.directory); }
  signal.throwIfAborted();
  try { await host.files.writeAtomic(destination, data, explicit ? "replace" : "reuse-identical-or-refuse"); }
  catch (error) { throw artifactWriteError(writeCause(error, explicit), destination, policy.directory); }
  // Publication is acknowledged even if cancellation arrives while it settles.
  return frozenJson(manifest) as ArtifactManifest;
}
/** Binary requests always reach writeArtifact; no inline or raw-byte bypass. */
export async function deliverBinary(request: AnyBinaryArtifactRequest, policy: ResolvedArtifactPolicy, host: Host, signal: AbortSignal, out?: string): Promise<ArtifactManifest> {
  const data = binaryBytes(request);
  return writeArtifact({ bytes: data, basename: request.basename, mediaType: request.mediaType, format: "binary", contains: "binary",
    reason: out === undefined ? "binary_request" : "explicit_out", ...(out !== undefined ? { out } : {}) }, policy, host, signal);
}

/** Pure pre-execution check; runtime-composition invokes before loading handlers. */
export function validateOutputBudget(budget?: Bytes): Bytes {
  const checked = bytes(budget === undefined ? protocolLimits.defaultOutput : budget);
  if (checked < protocolLimits.minimumOutput) throw new RangeError("Output budget must be at least 8192 bytes.");
  return checked;
}
/** Count only the final serialized streams, including framing and newlines. */
export function measureOutput(output: { readonly stdout: string; readonly stderr: string }): Bytes {
  return bytes(Buffer.byteLength(output.stdout) + Buffer.byteLength(output.stderr));
}
/** The final bound for every response class. Measures serialized UTF-8 across both
 * streams, spills/omits optional detail and retains valid required protocol fields.
 * Delivery failures preserve primary classification and known effect/recovery;
 * they never re-arbitrate guidance or dump an oversized body. Only this owner
 * constructs bounded RunResult; runtime-composition invokes it after assembly.
 */
export async function deliver(response: AssembledResponse, options: {
  readonly format: "text" | "json";
  readonly budget: Bytes;
  /** Absent when no app-free policy exists; optional spill then omits detail inline. */
  readonly artifacts?: CapturedArtifactPolicy;
  readonly host: Host;
  readonly signal: AbortSignal;
  readonly out?: string;
  readonly failureDetail?: number;
  readonly artifactLevel?: boolean;
  readonly onSpill?: (inlineBytes: Bytes) => void;
}): Promise<RunResult> {
  const budget = validateOutputBudget(options.budget);
  const inline = attemptResponse(response, options.format);
  const inlineBytes = bytes(inline.length);
  const finish = async (output: ReturnType<typeof renderResponse>, envelope: AnyEnvelope): Promise<RunResult> => {
    const result = bounded(output, budget);
    recordTestDelivery(options.signal, envelope);
    if (options.onSpill && inlineBytes > budget && options.out === undefined && !response.binary) {
      try { await options.onSpill(inlineBytes); } catch { /* Observation cannot change the finalized reply. */ }
    }
    return result;
  };
  const maxBytes = response.envelope.ok ? Infinity : options.failureDetail ?? protocolLimits.errorDetailBytes;
  const maxLines = response.envelope.ok || options.failureDetail !== undefined ? Infinity : protocolLimits.errorDetailLines;
  const diagnosticOverflow = options.format === "text" && !response.envelope.ok &&
    (inline.body.length > maxLines || inline.bodyBytes > maxBytes || response.envelope.error.secondary.length > protocolLimits.errorDetailLines);
  if (!response.binary && options.out === undefined && inlineBytes <= budget && !diagnosticOverflow) {
    return finish(projectOutput(response.envelope, inline.print(), options.format), response.envelope);
  }
  let manifest = response.envelope.payload?.kind === "artifact" ? response.envelope.payload.artifact : undefined;
  let failure: SecondaryFailure | undefined;
  if (response.binary || options.out !== undefined || options.artifacts && !manifest) {
    try {
      if (!options.artifacts) throw new ArtifactPolicyError({ code: "KERNEL_OUTPUT", message: "Artifact policy is unavailable because the command did not reach policy collection." });
      if (!options.artifacts.ok) throw new ArtifactPolicyError(options.artifacts.failure);
      const policy = await resolveArtifactPolicy(options.artifacts.policy, options.host, options.signal);
      if (response.binary) manifest = await deliverBinary(response.binary, policy, options.host, options.signal, options.out);
      else {
        // The artifact keeps the representation the caller asked to read. A chosen
        // destination holds the command's own result (JSON data, or its text rendering);
        // a spill holds the complete response. A failed response stays JSON in both
        // formats, so its structured diagnostics can be inspected without a rerun.
        const payload = response.envelope.payload;
        const asText = options.format === "text" && response.envelope.ok;
        const dataOnly = options.out !== undefined && payload?.kind === "inline" && (asText || options.format === "json");
        const content = dataOnly ? (asText ? response.primaryText : JSON.stringify(payload.data)) + "\n"
          : asText || options.format === "json" ? inline.print() : JSON.stringify(response.envelope) + "\n";
        manifest = await writeArtifact({ bytes: new TextEncoder().encode(content),
          ...(asText ? { format: "text", mediaType: "text/plain; charset=utf-8", basename: "response.txt" }
            : { format: "json", mediaType: "application/json", basename: "response.json" }),
          ...(options.out !== undefined ? { out: options.out } : {}),
          reason: options.out !== undefined ? "explicit_out" : inlineBytes > budget ? "stdout_budget_exceeded" : "diagnostics_exceeded",
          contains: dataOnly ? "data" : "response" },
        policy, options.host, options.signal);
      }
    } catch (error) {
      failure = error instanceof ArtifactPolicyError ? error.failure
        : { code: "KERNEL_OUTPUT", message: error instanceof ArtifactWriteError ? error.message : "Artifact delivery failed; optional detail omitted." };
    }
  }
  if (manifest && response.binary && !failure) {
    const envelope = decodeWireEnvelope({ ...response.envelope, payload: { kind: "artifact", artifact: manifest, summary: response.binary.summary } });
    const output = renderResponse({ ...response, envelope, primaryText: `${response.primaryText}\nartifact: ${JSON.stringify(manifest)}`.trimStart() }, options.format);
    if (measureOutput(output) <= budget && !diagnosticOverflow) return finish(output, envelope);
  }
  // An automatic spill is normal delivery: disclose the attempted size, not an issue.
  const spill = manifest?.reason === "stdout_budget_exceeded" ? { format: options.format, inlineBytes, maxBytes: budget } : undefined;
  const excerpt = !response.envelope.ok || !options.artifactLevel && options.out === undefined && !response.binary;
  const body = {
    lines: excerpt ? inline.body : [], bytes: excerpt ? inline.bodyBytes : 0, excerpt,
    tail: response.envelope.ok && response.presentation === "outcome", maxLines, maxBytes,
  };
  let last = response.envelope;
  for (const choice of compactChoices(response.envelope, manifest, failure, spill, diagnosticOverflow)) {
    const { envelope } = choice;
    last = envelope;
    if (options.format === "json") {
      const output = renderResponse({ ...response, envelope }, "json");
      if (measureOutput(output) <= budget) return finish(output, envelope);
    } else {
      // Keep shell references whenever they fit before dropping another detail.
      for (const short of [false, true]) {
        const text = fitText(response, body, choice, budget, short);
        if (text !== undefined) return finish(projectOutput(envelope, text, "text"), envelope);
      }
    }
  }
  // Escaped prose can expand beyond the reservation. Send the most compact
  // JSON on the requested channel, keeping all mandatory protocol fields.
  return finish(projectOutput(last, JSON.stringify(last) + "\n", options.format), last);
}

/** Only measured final streams receive delivery brands. No host/process handles. */
function bounded(output: ReturnType<typeof renderResponse>, budget: Bytes): RunResult {
  if (measureOutput(output) > budget) throw new RangeError("Mandatory response exceeds the output reservation.");
  return Object.freeze(output) as RunResult;
}

type Spill = NonNullable<Extract<AnyPayload, { readonly kind: "artifact" }>["spill"]>;
type Compact = { envelope: AnyEnvelope; keptIssues: boolean; collapsed: boolean };

/** Drop the hint before the issues. Try restoring it with reduced diagnostics
 * before replacing the primary message as a last resort. */
function* compactChoices(source: AnyEnvelope, manifest: ArtifactManifest | undefined, failure: SecondaryFailure | undefined,
  spill: Spill | undefined, diagnostics: boolean): Generator<Compact> {
  const { payload: _payload, hint, issues: _issues, error: original, ...protocol } = source;
  const payload = manifest ? { kind: "artifact", artifact: manifest, summary: { omitted: true }, ...(spill ? { spill } : {}) }
    : { kind: "inline", data: { omitted: true } };
  const complete = manifest?.contains === "response";
  const unavailable = [{ code: "KERNEL_OUTPUT", message: "Optional response detail omitted; no artifact available." }];
  const omitted = [{ code: "KERNEL_OUTPUT", message: manifest ? "Optional diagnostics omitted inline." : "Optional detail and repeated secondary diagnostics omitted." }];
  const created = source.ok && failure !== undefined;
  const failures = [...original?.secondary ?? [], ...(failure ? [failure] : [])];

  for (const [keepHint, reduce, replace] of [
    [true, false, false], [false, false, false], [true, true, false], [false, true, false], [false, true, true],
  ] as const) {
    const tail = keepHint && !created && hint ? { hint } : {};
    if (source.ok && !failure) {
      const issues = !manifest ? unavailable : !reduce ? source.issues : complete ? [] : omitted;
      yield { envelope: decodeWireEnvelope({ ...protocol, issues, payload, ...tail }),
        keptIssues: issues === source.issues, collapsed: false };
      continue;
    }
    const primary = original ?? kernelError(failure!.code, { message: "Artifact delivery failed.", why: failure!.message });
    const { details: _details, issues: primaryIssues, ...error } = primary;
    const collapsed = !created && failures.length > 0 && (reduce || diagnostics && failures.length > protocolLimits.errorDetailLines);
    const secondary = created ? [] : collapsed
      ? [...new Set(failures.map(item => item.code))].map(code => ({ code, message: "Omitted." })) : failures;
    const issues = replace ? undefined : !reduce && !diagnostics ? manifest ? primaryIssues ?? [] : unavailable
      : complete ? undefined : omitted;
    const listed = issues ? { issues } : {};
    const message = replace ? "Primary diagnostic detail omitted." : primary.message;
    const envelope = created
      ? { ...protocol, ok: false, payload, error: { ...error, message, ...listed, secondary } }
      : { ...protocol, error: { ...error, message, secondary, ...listed }, payload, ...tail };
    yield { envelope: decodeWireEnvelope(envelope), keptIssues: false, collapsed };
  }
}

type Body = { lines: readonly string[]; bytes: number; excerpt: boolean; tail: boolean; maxLines: number; maxBytes: number };

/** Keep whole lines from the requested end. Cut a single line only if none
 * fits, moving inward to a UTF-8 boundary. The ellipsis is new output, so
 * only the original bytes (including the newline) count as retained. */
function fitBody({ lines, tail, maxLines }: Body, room: number) {
  let used = 0;
  let count = 0;
  while (count < lines.length && count < maxLines) {
    const bytes = Buffer.byteLength(lines[tail ? lines.length - count - 1 : count]!) + 1;
    if (bytes + used > room) break;
    used += bytes;
    count++;
  }
  if (count) return { lines: tail ? lines.slice(-count) : lines.slice(0, count), used, fragment: false };
  const limit = room - Buffer.byteLength("…") - 1;
  if (lines.length && limit > 0) {
    const bytes = Buffer.from(lines[tail ? lines.length - 1 : 0]!);
    let i = tail ? bytes.length - limit : limit;
    while ((bytes[i]! & 0xc0) === 0x80) i += tail ? 1 : -1;
    const portion = tail ? bytes.subarray(i) : bytes.subarray(0, i);
    if (portion.length) return { lines: [tail ? "…" + portion : portion + "…"], used: portion.length + 1, fragment: true };
  }
  return { lines: [], used: 0, fragment: false };
}

function fitText(response: AssembledResponse, body: Body, choice: Compact, budget: number, short: boolean): string | undefined {
  const { envelope, keptIssues, collapsed } = choice;
  const { ok, payload } = envelope;
  const source = response.envelope;
  const artifact = payload?.artifact;
  const spill = payload?.spill;
  const saved = !artifact ? "the complete response could not be saved"
    : artifact.contains !== "response" ? "the omitted part is not saved; the artifact holds the requested export"
    : `the complete response is saved as ${artifact.format === "text" ? "text" : "JSON"} in the artifact`;
  const pointer = spill
    ? `notice: inline text output of ${spill.inlineBytes} bytes exceeds the ${budget}-byte budget; full response saved as ${artifact?.format === "text" ? "text" : "JSON"} in the artifact.`
    : artifact?.reason === "diagnostics_exceeded" ? "notice: diagnostic detail exceeds the inline limit; full response in artifact." : "";
  const plural = (n: number, word: string) => `${n} ${word}${n === 1 ? "" : "s"}`;
  const dropped: string[] = [];
  if (source.issues?.length && !keptIssues) dropped.push(plural(source.issues.length, "issue") + " omitted");
  if (source.hint && !envelope.hint) dropped.push("hint omitted");
  if (!body.excerpt && response.binary && response.primaryText) dropped.push("summary omitted");
  if (collapsed) dropped.push("secondary failures collapsed by code");
  if (source.error && source.error.message !== envelope.error?.message) dropped.push("error message omitted");

  // Original failure issues already appear in the excerpt. Leave omission
  // issues out of the printed frame only when the notice accounts for them.
  const showIssues = keptIssues || source.ok && !body.excerpt && !dropped.length;
  const frame = responseSections({ ...response, envelope, primaryText: "" }, short, showIssues);
  const artifactLine = artifact ? ["artifact: " + JSON.stringify(artifact)] : [];
  const fixed = lineBytes(frame.lead) + lineBytes(frame.body) + lineBytes(artifactLine) + lineBytes(frame.trail);
  const total = body.lines.length;
  function notice(count: number, omitted: number, fragment: boolean) {
    const losses = dropped.slice();
    if (count < total || fragment) {
      const cut = fragment ? `, the ${body.tail ? "first" : "last"} one cut` : "";
      losses.unshift(count
        ? `showing the ${body.tail ? "last" : "first"} ${count} of ${total} lines${cut} (${omitted} bytes omitted)`
        : `${plural(total, "line")} omitted (${omitted} bytes)`);
    }
    return losses.length ? `notice: partial output: ${losses.join("; ")}; ${saved}.` : "";
  }
  // Bracket a partial body. A failure's code and references always come first.
  function layout(label: string, bracket: boolean) {
    const opening = label ? [label] : [];
    const closing = !body.excerpt || !label ? pointer ? [pointer] : [] : bracket ? opening : [];
    const head = ok ? opening.concat(frame.lead) : frame.lead.concat(opening);
    const length = fixed + lineBytes(opening) + lineBytes(closing);
    return { length, print: (lines: readonly string[]) => head.concat(lines, frame.body, closing, artifactLine, frame.trail).join("\n") + "\n" };
  }
  if (total <= body.maxLines && body.bytes <= body.maxBytes) {
    const whole = layout(notice(total, 0, false), total > 0);
    if (whole.length + body.bytes <= budget) return whole.print(body.lines);
  }
  // Reserve the widest pair of notices before computing the retained bytes.
  const widest = layout(notice(total, body.bytes, total > 0), true);
  const kept = fitBody(body, Math.min(budget - widest.length, body.maxBytes));
  const partial = layout(notice(kept.lines.length, body.bytes - kept.used, kept.fragment), kept.lines.length > 0);
  if (partial.length + kept.used + (kept.fragment ? Buffer.byteLength("…") : 0) <= budget) return partial.print(kept.lines);
  return undefined;
}
