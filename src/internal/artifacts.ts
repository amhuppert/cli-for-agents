import { recordTestDelivery } from "./test-observation.js";
import type { AnyPayload, ArtifactPolicy, ResolvedArtifactPolicy, ArtifactManifest, AnyBinaryArtifactRequest } from "../disclosure.js";
import type { Host, RunResult } from "../runtime/index.js";
import type { AssembledResponse } from "./response.js";
import { exitCodeOf, renderResponse, textOutput, textSections } from "./response.js";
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
    `Artifact directory ${cause} Its path exceeds the diagnostic limit.`, protocolLimits.diagnosticSummary) });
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
  return new ArtifactWriteError(boundedSummary(
    path => `Artifact delivery failed for ${JSON.stringify(path(destination))} (artifact directory ${JSON.stringify(path(directory))}): ${cause}`,
    `Artifact delivery failed: ${cause} Destination and artifact directory paths exceed the diagnostic limit.`, protocolLimits.diagnosticSummary));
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
  // A content-addressed name is what an earlier receipt describes; an export never replaces it.
  if (metadata.out !== undefined && /^[a-f0-9]{64}-/.test(path.basename(destination))) throw artifactWriteError(
    "destination is a content-addressed artifact that an earlier receipt describes; choose another name.", destination, policy.directory);
  // The receipt must be reportable before anything is published or replaced.
  try { assertText(destination); }
  catch { throw artifactWriteError("destination path contains characters a receipt cannot report; choose another name.", destination, policy.directory); }
  const manifest = { path: destination, format: metadata.format, mediaType: metadata.mediaType,
    bytes: bytes(data.byteLength), sha256: hash, reason: metadata.reason, contains: metadata.contains };
  // Refuse an unreportable path before publishing anything.
  try { assertSerializedLimit(manifest, protocolLimits.manifest); }
  catch { throw artifactWriteError("artifact manifest exceeds its protocol byte limit.", destination, policy.directory); }
  signal.throwIfAborted();
  // A caller-named export replaces its earlier file; a content-addressed name never needs to.
  try { await host.files.writeAtomic(destination, data, metadata.out === undefined ? "reuse-identical-or-refuse" : "replace"); }
  catch (error) {
    const cause = hasCode(error, "EISDIR") ? "destination names a directory; name a file inside it."
      : error instanceof ArtifactCollisionError ? metadata.out === undefined ? "content-addressed name collision: a different file already holds this name; inspect the artifact directory."
        : "destination exists and is not a regular file; choose another name."
      : hasCode(error, "EACCES") || hasCode(error, "EPERM") ? "OS denied write access to the destination or its parent."
        : hasCode(error, "ENOSPC") ? "filesystem has no space for the artifact."
          : "filesystem write failed; inspect directory permissions and available space.";
    throw artifactWriteError(cause, destination, policy.directory);
  }
  // Publication is acknowledged even if cancellation arrives while it settles.
  return frozenJson(manifest) as ArtifactManifest;
}
/** Binary requests always reach writeArtifact; no inline or raw-byte bypass. */
export async function deliverBinary(request: AnyBinaryArtifactRequest, policy: ResolvedArtifactPolicy, host: Host, signal: AbortSignal, out?: string): Promise<ArtifactManifest> {
  const data = binaryBytes(request);
  return writeArtifact({ bytes: data, basename: request.basename, mediaType: request.mediaType, format: "binary", contains: "binary",
    reason: out === undefined ? "binary_request" : "explicit_out", ...(out !== undefined ? { out } : {}) }, policy, host, signal);
}

const encoder = new TextEncoder();
/** Pure pre-execution check; runtime-composition invokes before loading handlers. */
export function validateOutputBudget(budget?: Bytes): Bytes {
  const checked = bytes(budget === undefined ? protocolLimits.defaultOutput : budget);
  if (checked < protocolLimits.minimumOutput) throw new RangeError("Output budget must be at least 8192 bytes.");
  return checked;
}
/** Count only the final serialized streams, including framing and newlines. */
export function measureOutput(output: { readonly stdout: string; readonly stderr: string }): Bytes {
  return bytes(encoder.encode(output.stdout).byteLength + encoder.encode(output.stderr).byteLength);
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
  /** The caller selected a level declared artifact-eligible: an over-budget success
   * prints its notice and manifest only, as that level's planned delivery. */
  readonly artifactLevel?: boolean;
  /** The command's CommandSpec.failureDetail.maxBytes, when declared. */
  readonly failureDetailBytes?: Bytes;
  /** Told when the complete rendering exceeded the budget at a selection nobody
   * planned to be large: no --out, no binary result, no selected artifact-eligible level. */
  readonly onSpill?: (spill: Spill) => Promise<void>;
}): Promise<RunResult> {
  const budget = validateOutputBudget(options.budget);
  const finish = (output: ReturnType<typeof renderResponse>, envelope: AnyEnvelope): RunResult => {
    const result = bounded(output, budget);
    recordTestDelivery(options.signal, envelope);
    return result;
  };
  const inline = renderResponse(response, options.format);
  const inlineBytes = measureOutput(inline);
  // The application hears of an unplanned spill only after the response is final, so a
  // slow or failing sink can never cancel or change what it reports.
  const unplanned = inlineBytes > budget && !response.binary && options.out === undefined && !options.artifactLevel;
  const done = async (output: ReturnType<typeof renderResponse>, envelope: AnyEnvelope): Promise<RunResult> => {
    const result = finish(output, envelope);
    if (unplanned) await options.onSpill?.({ format: options.format, inlineBytes, maxBytes: budget });
    return result;
  };
  const sections = options.format === "text" ? textSections(response) : undefined;
  const limit = options.failureDetailBytes === undefined
    ? { bytes: protocolLimits.errorDetailBytes, lines: protocolLimits.errorDetailLines }
    : { bytes: bytes(options.failureDetailBytes), lines: Infinity };
  // A failure's detail beyond its limit moves to a complete artifact; delivery keeps
  // the part that fits inline. Secondary failures are counted separately because a
  // failed artifact write is itself reported there.
  const diagnosticOverflow = sections !== undefined && !response.envelope.ok && (sections.body.length > limit.lines
    || linesBytes(sections.body) > limit.bytes || response.envelope.error.secondary.length > protocolLimits.errorDetailLines);
  if (!response.binary && options.out === undefined && inlineBytes <= budget && !diagnosticOverflow) return done(inline, response.envelope);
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
        const content = asText ? dataOnly ? `${response.primaryText}\n` : inline.stdout
          : `${JSON.stringify(dataOnly && payload?.kind === "inline" ? payload.data : response.envelope)}\n`;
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
    if (measureOutput(output) <= budget && !diagnosticOverflow) return done(output, envelope);
  }
  // An automatic spill is normal delivery: disclose the attempted size, not an issue.
  const spill = manifest?.reason === "stdout_budget_exceeded" ? { format: options.format, inlineBytes, maxBytes: budget } : undefined;
  // Optional parts leave in this order while required protocol does not fit: success
  // issues and repeated secondary detail, then the hint, then the primary message.
  const envelopes = rungs.map(rung => compactEnvelope(response.envelope, manifest, failure, spill, rung, diagnosticOverflow));
  if (sections) {
    // A failure always keeps the detail that fits. A success keeps a head (a tail for an
    // outcome command) when its overflow was not planned: no --out, no binary result and
    // no selected artifact-eligible level.
    const excerpt = !response.envelope.ok || !options.artifactLevel && options.out === undefined && !response.binary;
    const text = { response, manifest, budget, excerpt, failure,
      body: excerpt ? sections.body : [], end: response.envelope.ok && response.presentation === "outcome" ? "tail" as const : "head" as const,
      limit: response.envelope.ok ? { bytes: Infinity, lines: Infinity } : limit };
    for (const envelope of envelopes) for (const compactReferences of [false, true]) {
      const output = composeText({ ...text, envelope, compactReferences });
      if (measureOutput(output) <= budget) return done(output, envelope);
    }
    // JSON is also a lossless emergency text representation when prose escaping
    // expands Unicode separators beyond the reservation. Route by classification.
    const envelope = envelopes.at(-1)!;
    return done(textOutput(envelope.ok, [JSON.stringify(envelope)], exitCodeOf(envelope)), envelope);
  }
  let envelope = envelopes[0]!;
  for (const candidate of envelopes) {
    envelope = candidate;
    if (measureOutput(renderResponse({ ...response, envelope, primaryText: "" }, "json")) <= budget) break;
  }
  return done(renderResponse({ ...response, envelope, primaryText: "" }, "json"), envelope);
}

function linesBytes(lines: readonly string[]): number {
  return lines.reduce((sum, line) => sum + encoder.encode(line).byteLength + 1, 0);
}
/** The longest run of whole lines from one end within both limits. When not even one
 * whole line fits, a UTF-8-safe fragment of it, marked with an ellipsis on its cut side. */
function fitLines(lines: readonly string[], end: "head" | "tail", maxBytes: number, maxLines: number): {
  readonly kept: readonly string[]; readonly whole: number; readonly fragment: boolean; readonly omittedBytes: number;
} {
  const ordered = end === "head" ? lines : [...lines].reverse();
  const kept: string[] = [];
  let used = 0;
  for (const line of ordered) {
    const cost = encoder.encode(line).byteLength + 1;
    if (kept.length >= maxLines || used + cost > maxBytes) break;
    kept.push(line); used += cost;
  }
  let fragment = false;
  const marker = "…";
  const available = maxBytes - 1 - encoder.encode(marker).byteLength;
  if (kept.length === 0 && ordered.length > 0 && maxLines >= 1 && available > 0) {
    const characters = Array.from(ordered[0]!);
    const taken: string[] = [];
    let size = 0;
    for (const character of end === "head" ? characters : characters.reverse()) {
      const cost = encoder.encode(character).byteLength;
      if (size + cost > available) break;
      taken.push(character); size += cost;
    }
    if (taken.length) {
      const portion = end === "head" ? taken.join("") : taken.reverse().join("");
      kept.push(end === "head" ? `${portion}${marker}` : `${marker}${portion}`);
      // The fragment keeps its line's newline; only the cut characters are omitted.
      used = size + 1; fragment = true;
    }
  }
  return { kept: end === "head" ? kept : kept.reverse(), whole: fragment ? 0 : kept.length, fragment, omittedBytes: linesBytes(lines) - used };
}

/** Every part of the source rendering a compact envelope left out, outside the body. */
function droppedParts(input: { readonly response: AssembledResponse; readonly envelope: AnyEnvelope; readonly excerpt: boolean; readonly failure: SecondaryFailure | undefined }): string[] {
  const { response, envelope } = input;
  const source = response.envelope;
  const dropped: string[] = [];
  const sourceIssues = source.ok ? source.issues : [];
  if (sourceIssues.length && !(envelope.ok && JSON.stringify(envelope.issues) === JSON.stringify(sourceIssues))) {
    dropped.push(`${sourceIssues.length} issue${sourceIssues.length === 1 ? "" : "s"} omitted`);
  }
  if (source.hint && !envelope.hint) dropped.push("hint omitted");
  // A binary export's file holds its bytes, not the summary text that did not fit.
  if (!input.excerpt && response.binary && response.primaryText) dropped.push("summary omitted");
  if (!source.ok && !envelope.ok) {
    // Delivery appends its own failure; collapsing either list is an omission.
    const listed = [...source.error.secondary, ...(input.failure ? [input.failure] : [])];
    if (JSON.stringify(envelope.error.secondary) !== JSON.stringify(listed)) dropped.push("secondary failures collapsed by code");
    if (envelope.error.message !== source.error.message) dropped.push("error message omitted");
  }
  return dropped;
}
/** One text delivery: the compact envelope's protocol frame, as much of the original
 * body as fits, and one notice before and after the excerpt naming every omission. */
function composeText(input: {
  readonly response: AssembledResponse; readonly envelope: AnyEnvelope; readonly excerpt: boolean;
  readonly failure: SecondaryFailure | undefined; readonly manifest: ArtifactManifest | undefined; readonly budget: Bytes; readonly body: readonly string[];
  readonly end: "head" | "tail"; readonly limit: { readonly bytes: number; readonly lines: number }; readonly compactReferences: boolean;
}): ReturnType<typeof renderResponse> {
  const { response, envelope, manifest, body, end } = input;
  const source = response.envelope;
  // A failure's body already prints its issue and details lines, and a printed notice
  // discloses what was omitted: the frame repeats neither.
  const noticed = input.excerpt || droppedParts(input).length > 0;
  // Issues left on a compact success are delivery's own omission markers once the source's were dropped.
  const synthetic = envelope.ok && JSON.stringify(envelope.issues) !== JSON.stringify(source.ok ? source.issues : []);
  const frameEnvelope = envelope.ok ? noticed && synthetic ? decodeWireEnvelope({ ...envelope, issues: [] }) : envelope
    : source.ok && !noticed ? envelope : (() => {
      const { issues: _issues, details: _details, ...error } = envelope.error;
      return decodeWireEnvelope({ ...envelope, error });
    })();
  const frame = textSections({ ...response, envelope: frameEnvelope, primaryText: "" }, input.compactReferences);
  const exitCode = exitCodeOf(frameEnvelope);
  const dropped = droppedParts(input);
  // Only a response artifact holds what text omitted; an export holds its own result.
  const saved = manifest?.contains === "response" ? `the complete response is saved as ${manifest.format === "text" ? "text" : "JSON"} in the artifact`
    : manifest ? "the omitted part is not saved; the artifact holds the requested export" : "the complete response could not be saved";
  const partial = (kept: number, fragment: boolean, omitted: number, cut: boolean): string => `notice: partial output: ${[
    ...(!cut ? [] : kept === 0 ? [`${body.length} line${body.length === 1 ? "" : "s"} omitted (${omitted} bytes)`]
      : [`showing the ${end === "head" ? "first" : "last"} ${kept} of ${body.length} lines${fragment ? `, the ${end === "head" ? "last" : "first"} one cut` : ""} (${omitted} bytes omitted)`]),
    ...dropped].join("; ")}; ${saved}.`;
  const spill = envelope.payload?.kind === "artifact" ? envelope.payload.spill : undefined;
  // inlineBytes measures the requested format's rendering. A JSON artifact is compact
  // JSON, so its size differs; a successful text spill saves exactly the attempted text.
  const pointer = spill ? `notice: inline ${spill.format === "json" ? "JSON" : "text"} output of ${spill.inlineBytes} bytes exceeds the ${spill.maxBytes}-byte budget; full response saved as ${manifest?.format === "text" ? "text" : "JSON"} in the artifact.`
    : manifest?.reason === "diagnostics_exceeded" ? "notice: diagnostic detail exceeds the inline limit; full response in artifact." : undefined;
  const artifact = manifest ? [`artifact: ${JSON.stringify(manifest)}`] : [];
  // The notice brackets kept lines (first on a success's stdout, after a failure's error
  // frame) and sits beside the artifact; with no lines kept it appears once. A receipt
  // without an excerpt keeps its pointer and adds the notice only for dropped parts.
  const compose = (kept: readonly string[], notice: string | undefined, bracket = kept.length > 0): ReturnType<typeof renderResponse> => {
    // A notice with nothing to bracket appears once, first, so head -1 still discloses the omission.
    const opening = notice !== undefined ? [notice] : [];
    const closing = !input.excerpt ? [manifest ? pointer : undefined] : notice === undefined ? [manifest ? pointer : undefined] : bracket ? [notice] : [];
    return textOutput(frameEnvelope.ok, [...frameEnvelope.ok ? opening : [], ...frame.lead, ...frameEnvelope.ok ? [] : opening, ...kept,
      ...frame.body, ...closing.filter((line): line is string => line !== undefined), ...artifact, ...frame.trail], exitCode);
  };
  // A response that fits whole needs a notice only for parts dropped elsewhere.
  const total = linesBytes(body);
  if (body.length <= input.limit.lines && total <= input.limit.bytes) {
    const whole = compose(body, dropped.length ? partial(body.length, false, 0, false) : undefined);
    if (measureOutput(whole) <= input.budget) return whole;
  }
  // Size the room against the widest notice this body could need, bracketing included, so one pass suffices.
  const room = input.budget - measureOutput(compose([], partial(body.length, true, total, body.length > 0), true));
  const fit = fitLines(body, end, Math.max(0, Math.min(room, input.limit.bytes)), input.limit.lines);
  const cut = fit.kept.length < body.length || fit.fragment;
  return compose(fit.kept, cut || dropped.length ? partial(fit.kept.length, fit.fragment, fit.omittedBytes, cut) : undefined);
}

/** Only measured final streams receive delivery brands. No host/process handles. */
function bounded(output: ReturnType<typeof renderResponse>, budget: Bytes): RunResult {
  if (measureOutput(output) > budget) throw new RangeError("Mandatory response exceeds the output reservation.");
  return Object.freeze(output) as RunResult;
}

type Spill = NonNullable<Extract<AnyPayload, { readonly kind: "artifact" }>["spill"]>;
type Rung = { readonly hint: boolean; readonly compactSecondary: boolean; readonly message: boolean };
const rungs: readonly Rung[] = [
  { hint: true, compactSecondary: false, message: true },
  // One hint line goes before every issue does; the hint stays when only issues must go.
  { hint: false, compactSecondary: false, message: true },
  { hint: true, compactSecondary: true, message: true },
  { hint: false, compactSecondary: true, message: true },
  // Diagnostic prose is optional detail. Keep the primary code/class/rationale
  // and every secondary code when all protocol groups fill their reservation.
  { hint: false, compactSecondary: true, message: false },
];
function compactEnvelope(source: AnyEnvelope, manifest: ArtifactManifest | undefined, failure: SecondaryFailure | undefined, spill: Spill | undefined,
  rung: Rung, compactDiagnostics = false): AnyEnvelope {
  const envelope = compactProtocol(source, manifest, failure, spill, rung.compactSecondary, compactDiagnostics);
  // A hint stays while it fits, unless delivery itself failed a successful response.
  const hinted = rung.hint && source.hint && !envelope.instruction && source.ok === envelope.ok ? decodeWireEnvelope({ ...envelope, hint: source.hint }) : envelope;
  if (rung.message || hinted.ok) return hinted;
  // The replaced message itself discloses the omission, so the separate omission issue goes too.
  const { issues: _issues, ...error } = hinted.error;
  return decodeWireEnvelope({ ...hinted, error: { ...error, message: "Primary diagnostic detail omitted." } });
}
function compactProtocol(source: AnyEnvelope, manifest?: ArtifactManifest, failure?: SecondaryFailure, spill?: Spill,
  compactSecondary = false, compactDiagnostics = false): AnyEnvelope {
  const { payload: _payload, hint: _hint, ...protocol } = source;
  const payload = manifest ? { kind: "artifact", artifact: manifest, summary: { omitted: true }, ...(spill ? { spill } : {}) }
    : { kind: "inline", data: { omitted: true } };
  // Legitimate issues stay while they fit. A complete response artifact discloses any
  // it later drops; only detail with no complete artifact needs an omission issue.
  const complete = manifest?.contains === "response";
  const unavailable = [{ code: "KERNEL_OUTPUT", message: "Optional response detail omitted; no artifact available." }];
  const omitted = [{ code: "KERNEL_OUTPUT", message: manifest ? "Optional diagnostics omitted inline." : "Optional detail and repeated secondary diagnostics omitted." }];
  if (source.ok && !failure) return decodeWireEnvelope({ ...protocol, payload,
    issues: !manifest ? unavailable : !compactSecondary ? source.issues : complete ? [] : omitted });
  const primary = source.ok ? kernelError(failure!.code, { message: "Artifact delivery failed.", why: failure!.message }) : source.error;
  const { details: _details, issues: primaryIssues, ...error } = primary;
  const { issues: _successIssues, ...fields } = protocol as typeof protocol & { readonly issues?: unknown };
  const failures = source.ok ? [] : [...source.error.secondary, ...(failure ? [failure] : [])];
  // Preserve full facts when feasible. For unbounded diagnostic counts/details,
  // keep one structured fact per finite catalog code and disclose omitted detail.
  const secondary = compactSecondary || compactDiagnostics && failures.length > protocolLimits.errorDetailLines
    ? [...new Set(failures.map(item => item.code))].map(code => ({ code, message: "Omitted." })) : failures;
  const issues = !compactSecondary && !compactDiagnostics ? manifest ? primaryIssues : unavailable : complete ? undefined : omitted;
  return decodeWireEnvelope({ ...fields, ok: false, payload, error: { ...error, ...(issues ? { issues } : {}), secondary } });
}
