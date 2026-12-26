import { recordTestEvent } from "./test-observation.js";
import type { ParsedInvocation } from "./registry.js";
import type { InputFileSource, ResolvedRunRequest } from "../runtime/index.js";
import type { CheckedInput, InputSource } from "./input-model.js";
import { expectedValue, scalar } from "./input-model.js";
import type { Issue, KernelCode } from "../results.js";
import { kernelError, kernelErrors, protocolLimits } from "../results.js";
import { commandData } from "./declarations.js";
import { defaultExport, executableRecord, payloadModule, schemaResult } from "./runner-modules.js";
import type { LazyPayload } from "./runner-modules.js";
import { assertRecord, boundedSummary, frozenJson, thrownName } from "./validation.js";
import { hasCode, InputOverflowError } from "./host.js";
import { checkedSha256 } from "../values.js";
import type { Sha256 } from "../values.js";
import type { Flag } from "../input.js";
export type LocalInput = {
  readonly args: CheckedInput["args"]; readonly flags: CheckedInput["flags"]; readonly globals: CheckedInput["globals"];
  readonly inputFiles: readonly InputFileSource[];
  readonly payload?: unknown; readonly payloadHash?: Sha256; readonly module: Readonly<Record<string, unknown>>; readonly decoder?: LazyPayload;
};
export type InputDiagnostic = { readonly message: string; readonly why: string };
/** A contract failure keeps the caught error (a handler module that cannot load, a
 * malformed decoder result) so execution can report its cause. */
export type LocalResolution = { readonly ok: true; readonly input: LocalInput }
  | { readonly ok: false; readonly code: KernelCode; readonly issues?: readonly Issue[]; readonly diagnostic?: InputDiagnostic; readonly error?: unknown };

/** A local input stage failure described without file contents or raw exception text. */
class InputFailure extends TypeError {
  constructor(readonly diagnostic: InputDiagnostic) { super(diagnostic.why); }
}
function readCause(error: unknown): string {
  if (hasCode(error, "ENOENT")) return "file does not exist.";
  if (hasCode(error, "EISDIR")) return "path is a directory, not a file.";
  if (hasCode(error, "ENOTDIR")) return "a parent path component is not a directory.";
  if (hasCode(error, "EACCES") || hasCode(error, "EPERM")) return "OS denied read access.";
  const errno = ["ENAMETOOLONG", "ELOOP", "ENXIO"].find(code => hasCode(error, code));
  const code = errno ? ` (${errno})` : "";
  return `file read failed${code}; check that it is a readable regular file.`;
}
/** Admit known syntax reasons only. Raw parser prose can echo file contents. */
function jsonCause(error: unknown, text: string): string {
  const message = error instanceof SyntaxError ? error.message : "";
  const details = /^(Expected .+) in JSON at position (\d+)\b/u.exec(message);
  if (details && Number(details[2]) < text.length && [
    "Expected ',' or '}' after property value", "Expected ',' or ']' after array element",
    "Expected ':' after property name", "Expected double-quoted property name",
  ].includes(details[1]!)) {
    const before = text.slice(0, Number(details[2])).split("\n");
    return `${details[1]} at line ${before.length} column ${before.at(-1)!.length + 1}.`;
  }
  if (message.startsWith("Unexpected end") || message.startsWith("Unterminated string") ||
    (details && Number(details[2]) === text.length)) return "Unexpected end of JSON input.";
  return "Unexpected token.";
}

// JSON.parse accepts isolated UTF-16 units and drops repeated keys. Inspect
// strings in the original, syntax-checked stream. A colon identifies a key,
// and only Unicode escapes can introduce a surrogate into decoded UTF-8.
function jsonProblem(text: string): string | undefined {
  const scopes: Set<string>[] = [];
  for (const match of text.matchAll(/[{}]|"(?:[^"\\]|\\[^])*"(\s*:)?/gu)) {
    if (match[0] === "{") scopes.push(new Set());
    else if (match[0] === "}") scopes.pop();
    else if (match[1] || match[0].includes("\\u")) {
      const value: string = JSON.parse(match[1] ? match[0].slice(0, -match[1].length) : match[0]);
      if (/\p{Surrogate}/u.test(value)) return "Unpaired Unicode surrogate.";
      if (!match[1]) continue;
      const names = scopes.at(-1)!;
      if (names.has(value)) return "Duplicate JSON field.";
      names.add(value);
    }
  }
  return undefined;
}

export async function resolveLocalInput<Contexts, Code extends string, G extends Readonly<Record<string, Flag>>>(
  invocation: ParsedInvocation<Contexts, Code, G>, request: ResolvedRunRequest,
): Promise<LocalResolution> {
  let phase: KernelCode = "KERNEL_CONTRACT";
  try {
    const { input, command } = invocation;
    const { model, handler } = commandData(command);
    const fail = (source: InputSource | undefined, message: string, cause: string): InputFailure => {
      if (!source) return new InputFailure({ message, why: `Payload --${model.spec.payload!.textInput!.flag} ${cause}` });
      const definition = source.kind === "argument" || source.kind === "payload" ? undefined : model.flags[source.name]!.definition;
      const label = source.kind === "payload" ? `Payload --${source.name}` : source.kind === "argument" ? `Argument <${source.name}>`
        : `${definition!.secret ? "Secret " : ""}${source.kind === "global" ? "Global" : "Flag"} --${source.name}${definition!.value.kind === "file" ? "" : "-file"}`;
      if (definition?.secret) return new InputFailure({ message, why: `${label} ${cause}` });
      return new InputFailure({ message, why: boundedSummary(
        path => `${label} ${source.path === "-" ? "stdin" : JSON.stringify(path(source.path))} ${cause}`,
        `${label} ${cause} Its path exceeds the diagnostic limit.`, protocolLimits.diagnosticSummary, `${label} ${cause}`) });
    };
    const args = { ...input.args }; const flags = { ...input.flags }; const globals = { ...input.globals };
    phase = "KERNEL_INPUT";
    request.signal.throwIfAborted();
    if (input.sources.filter(source => source.path === "-").length > 1) throw new TypeError("Multiple stdin consumers.");
    for (const credential of input.credentials) {
      const value = Object.hasOwn(request.env, credential.env) ? request.env[credential.env] : undefined;
      if (value === undefined) { if (credential.required) throw new TypeError("Missing credential."); continue; }
      const definition = model.flags[credential.name]!.definition;
      (credential.global ? globals : flags)[credential.name] = scalar(definition.value, value);
    }
    for (const [name, entry] of Object.entries(model.flags)) {
      if (!entry.definition.fileSource) continue;
      const values = entry.global ? globals : flags;
      if (Object.hasOwn(values, name) && new TextEncoder().encode(String(values[name])).byteLength > entry.definition.fileSource.maxBytes) {
        throw new TypeError("Inline text exceeds its source byte limit.");
      }
    }
    let payload: unknown; let payloadBytes: Uint8Array | undefined; let payloadText = input.payloadText;
    for (const source of input.sources) {
      request.signal.throwIfAborted();
      let data: unknown;
      try {
        data = await (source.path === "-" ? request.host.files.readStdin(source.maxBytes, request.signal)
          : request.host.files.read(source.path, source.maxBytes, request.signal));
      } catch (error) {
        if (error instanceof InputOverflowError) throw fail(source, "Input file exceeds its byte limit.", `exceeds the ${source.maxBytes}-byte limit.`);
        throw fail(source, "Input file could not be read.", `could not be read: ${readCause(error)}`);
      }
      request.signal.throwIfAborted();
      if (!(data instanceof Uint8Array)) throw new TypeError("Invalid bounded read.");
      if (data.byteLength > source.maxBytes) throw fail(source, "Input file exceeds its byte limit.", `exceeds the ${source.maxBytes}-byte limit.`);
      let text: string;
      try { text = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(data); }
      catch { throw fail(source, "Input is not valid UTF-8.", "is not valid UTF-8 text."); }
      if (source.kind === "payload") {
        if (source.name !== "file") payloadText = text;
        else {
          let parsed: unknown;
          try { parsed = JSON.parse(text); }
          catch (error) { throw fail(source, "Input is not valid JSON.", `is not valid JSON: ${jsonCause(error, text)}`); }
          const problem = jsonProblem(text);
          if (problem) throw fail(source, "Input is not valid JSON.", problem);
          try { payload = frozenJson(parsed); }
          catch { throw fail(source, "Input is not valid JSON.", "Nonfinite number."); }
          payloadBytes = new Uint8Array(data);
        }
      } else if (source.kind === "argument") args[source.name] = text;
      else {
        const definition = model.flags[source.name]!.definition;
        // A file alternative preserves every decoded character, including BOM and NUL.
        const value = definition.value;
        if (value.kind === "string" && (text.length < (value.minLength ?? 0) || text.length > (value.maxLength ?? Infinity))) {
          throw fail(source, "Input file value is invalid.", `expected ${expectedValue(value)}, measured length ${text.length}.`);
        }
        (source.kind === "global" ? globals : flags)[source.name] = text;
      }
    }
    if (payloadText !== undefined) {
      const { field, flag } = model.spec.payload!.textInput!;
      const file = input.sources.find(source => source.kind === "payload" && source.name === "file");
      if (file === undefined) payload = frozenJson({ [field]: payloadText });
      else {
        // The file carries the settings and the text its document: one object, each field named once.
        const text = `--${flag}${input.payloadText === undefined ? "-file" : ""}`;
        if (typeof payload !== "object" || payload === null || Array.isArray(payload)) {
          throw fail(file, "Payload file cannot take a text input.", `must hold a JSON object to be combined with ${text}: the text becomes its field ${JSON.stringify(field)}.`);
        }
        if (Object.hasOwn(payload, field)) {
          throw fail(file, "Payload names its text field twice.", `already holds field ${JSON.stringify(field)}, which ${text} supplies; give it once.`);
        }
        payload = frozenJson({ ...payload, [field]: payloadText });
        if (new TextEncoder().encode(JSON.stringify(payload)).byteLength > file.maxBytes) {
          throw fail(file, "Payload exceeds its byte limit.", `and ${text} together exceed the ${file.maxBytes}-byte limit.`);
        }
      }
      payloadBytes = new TextEncoder().encode(JSON.stringify(payload));
    }
    phase = "KERNEL_CONTRACT";
    recordTestEvent(request.signal, { type: "handler.load", commandPath: command.spec.path });
    const loaded: unknown = await handler();
    request.signal.throwIfAborted();
    const exported = defaultExport(loaded);
    let module: Readonly<Record<string, unknown>>; let decoder: LazyPayload | undefined;
    if (model.spec.payload) {
      decoder = payloadModule(exported, model.spec.effects);
      module = decoder.handler;
      phase = "KERNEL_INPUT";
      let result: unknown;
      try { result = await decoder.decode["~standard"].validate(payload); }
      catch (error) {
        throw fail(input.sources.find(source => source.kind === "payload"), "Payload decoder failed.", `decoder threw ${thrownName(error) ?? "a non-Error value"} instead of returning schema issues.`);
      }
      request.signal.throwIfAborted();
      phase = "KERNEL_CONTRACT";
      const decoded = schemaResult(result);
      if (!decoded.ok) {
        const why = payloadText !== undefined && input.file !== undefined && model.spec.payload.combinedWhy;
        return { ok: false, code: "KERNEL_INPUT", issues: decoded.issues,
          ...(why ? { diagnostic: { message: kernelErrors.KERNEL_INPUT.description, why } } : {}) };
      }
      payload = decoded.value;
    } else module = Object.freeze(executableRecord(exported));
    let payloadHash: Sha256 | undefined;
    if (decoder?.kind === "write") {
      if (!payloadBytes) throw new TypeError("Missing payload bytes.");
      payloadHash = checkedSha256(await request.host.sha256(payloadBytes));
      request.signal.throwIfAborted();
    }
    const inputFiles = input.sources
      .filter(source => source.kind === "argument" || source.kind === "payload" || !model.flags[source.name]?.definition.secret)
      .map(({ kind, name, path }) => ({ kind, name, path }));
    const resolved = frozenJson({ args, flags, globals, inputFiles }); assertRecord(resolved);
    return { ok: true, input: Object.freeze({ ...resolved, module, ...(decoder ? { decoder, payload } : {}), ...(payloadHash ? { payloadHash } : {}) }) };
  } catch (error) {
    if (request.signal.aborted) return { ok: false, code: "KERNEL_CANCELLED" };
    if (error instanceof InputFailure) {
      // The catalog owner checks the summary bounds; an unreportable detail keeps the plain refusal.
      try { kernelError("KERNEL_INPUT", error.diagnostic); return { ok: false, code: "KERNEL_INPUT", diagnostic: error.diagnostic }; } catch {}
    }
    return { ok: false, code: phase, ...(phase === "KERNEL_CONTRACT" ? { error } : {}) };
  }
}
