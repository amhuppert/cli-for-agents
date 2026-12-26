import type { JsonValue } from "../values.js";
import type { Invocation } from "../commands.js";

/** This library refusing a value from its caller. Execution reports a handler that lets
 * one escape as a contract defect (KERNEL_CONTRACT), not as an unacknowledged outcome. */
export class ContractError extends TypeError {
  override readonly name = "ContractError";
}
/** Run a public constructor's checks, rethrowing their TypeError as a ContractError. */
export function contractCheck<T>(check: () => T): T {
  try { return check(); }
  catch (error) { throw error instanceof TypeError && !(error instanceof ContractError) ? new ContractError(error.message) : error; }
}

/** An Error's class name when it is a plain identifier; callers word the other cases. */
export function thrownName(value: unknown): string | undefined {
  return value instanceof Error && /^[A-Za-z_$][\w$]{0,63}$/u.test(value.name) ? value.name : undefined;
}

/** Shared boundary checks stay free of host capabilities and package dependencies. */
export function assertNonnegativeInteger(value: unknown): asserts value is number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0) {
    throw new TypeError("Expected a nonnegative safe integer.");
  }
}

/** Reject terminal controls and lone surrogates without changing application text. */
export function assertText(value: unknown): asserts value is string {
  if (typeof value !== "string" || value.trim().length === 0
    || /[\p{Cc}\p{Cs}]/u.test(value)) {
    throw new TypeError("Expected nonempty text without control characters or lone surrogates.");
  }
}

export function assertIdentifier(value: unknown): asserts value is string {
  assertText(value);
  if (/\s/u.test(value)) throw new TypeError("Identifiers cannot contain whitespace.");
}

/** Shared artifact request/wire syntax; MIME tokens permit bounded parameters. */
export function assertMediaType(value: unknown): asserts value is string {
  // Quoted parameters allow printable ASCII except unescaped quotes/backslashes.
  if (typeof value !== "string" || value.length > 127
    || !/^[\w!#$%&'*+.^`|~-]+\/[\w!#$%&'*+.^`|~-]+(?:; *[\w!#$%&'*+.^`|~-]+=(?:[\w!#$%&'*+.^`|~-]+|"(?:[ !#-\[\]-~]|\\[ -~])*"))*$/.test(value)) throw new TypeError("Invalid artifact media type.");
}

/** Writing and remote decoding admit the same artifact metadata combinations. */
export function assertArtifactMetadata({ mediaType, format, reason, contains }: Readonly<Record<string, unknown>>): void {
  assertMediaType(mediaType);
  if (!(["stdout_budget_exceeded", "diagnostics_exceeded", "explicit_out", "binary_request"] as readonly unknown[]).includes(reason)
    || (format === "binary" ? contains !== "binary"
      : format !== "json" && format !== "text"
        || contains !== "response" && contains !== "data")) throw new TypeError("Invalid artifact metadata.");
}

/** JSON is the only data the kernel carries across a boundary: plain objects and
 * arrays holding finite numbers, strings, booleans and null. Values that
 * JSON.stringify would drop or rewrite silently (undefined, functions, NaN,
 * holes, class instances) are caller bugs and fail here instead. */
function replacer(this: unknown, key: string, value: unknown): unknown {
  const raw: unknown = (this as Record<string, unknown>)[key];
  if (raw === undefined || typeof raw === "function" || typeof raw === "symbol" || typeof raw === "bigint"
    || typeof raw === "number" && !Number.isFinite(raw)) throw new TypeError("Expected finite JSON data.");
  if (raw !== null && typeof raw === "object") {
    if (Array.isArray(raw)) {
      if (Object.keys(raw).length !== raw.length) throw new TypeError("JSON arrays must be dense and undecorated.");
    } else {
      const prototype: unknown = Object.getPrototypeOf(raw);
      if (prototype !== Object.prototype && prototype !== null) throw new TypeError("JSON data must contain only plain objects and arrays.");
    }
  }
  return value;
}

export function serializedJson(value: unknown): string {
  let text: string | undefined;
  try { text = JSON.stringify(value, replacer); }
  catch (error) { throw error instanceof TypeError ? error : new TypeError("JSON data could not be serialized."); }
  if (text === undefined) throw new TypeError("Expected finite JSON data.");
  return text;
}
/** An observation only; constructors must retain a snapshot before checking shape/size. */
export function assertJsonValue(value: unknown): asserts value is JsonValue {
  serializedJson(value);
}

/** Fit quoted paths to a serialized limit. Omit an unprintable path even if it fits. */
export function boundedSummary(render: (path: (value: string) => string) => string, fallback: string, limit: number, bare: string): string {
  let valid = true;
  const full = (value: string): string => {
    if (/\p{Cs}/u.test(value)) valid = false;
    return value;
  };
  const shorten = (value: string): string => value.length <= 80 ? value : `${value.slice(0, 40)}…${value.slice(-39)}`;
  for (const path of [full, shorten]) {
    const summary = render(path);
    if (!valid || /[\p{Cc}\p{Cs}]/u.test(summary)) return bare;
    if (new TextEncoder().encode(JSON.stringify(summary)).byteLength <= limit) return summary;
  }
  return fallback;
}
/** Count the actual JSON representation, including quotes, escapes and UTF-8 expansion. */
export function assertSerializedLimit(value: unknown, limit: number): void {
  assertNonnegativeInteger(limit);
  if (new TextEncoder().encode(serializedJson(value)).byteLength > limit) {
    throw new TypeError("Serialized JSON exceeds its byte limit.");
  }
}

/** Detach and deep-freeze: the caller keeps its object, the kernel keeps a JSON copy. */
export function frozenJson<T>(value: T): T {
  const snapshot: T = JSON.parse(serializedJson(value));
  const pending: unknown[] = [snapshot];
  while (pending.length > 0) {
    const current = pending.pop();
    if (current !== null && typeof current === "object") {
      Object.freeze(current);
      for (const key of Object.keys(current)) pending.push((current as Record<string, unknown>)[key]);
    }
  }
  return snapshot;
}

export function assertRecord(value: unknown): asserts value is Record<string, unknown> {
  assertJsonValue(value);
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    throw new TypeError("Expected a plain record.");
  }
}

export function assertFields(value: Record<string, unknown>, required: readonly string[], optional: readonly string[] = []): void {
  if (required.some(key => !Object.hasOwn(value, key))
    || Object.keys(value).some(key => !required.includes(key) && !optional.includes(key))) {
    throw new TypeError("Record fields do not match the contract.");
  }
}

/** Shape only: registry/delivery still owns membership, runnable inputs and secret checks. */
export function assertInvocation(value: unknown, effect?: "read"): asserts value is Pick<Invocation, "path" | "effects" | "args" | "flags" | "passthrough"> {
  assertRecord(value);
  assertFields(value, ["path", "effects", "args", "flags"], ["passthrough"]);
  assertText(value["path"]);
  if (value["path"].split(" ").some(part => !part || /\s/u.test(part))) {
    throw new TypeError("Expected a space-separated command path.");
  }
  if ((value["effects"] !== "read" && value["effects"] !== "write")
    || (effect !== undefined && value["effects"] !== effect)) {
    throw new TypeError("Invalid invocation effect.");
  }
  for (const key of ["args", "passthrough"]) {
    if (key === "passthrough" && !Object.hasOwn(value, key)) continue;
    const tokens = value[key];
    if (!Array.isArray(tokens) || tokens.some(token => typeof token !== "string" || /[\p{Cc}\p{Cs}]/u.test(token))) {
      throw new TypeError("Expected invocation string tokens without control characters.");
    }
  }
  const flags = value["flags"];
  assertRecord(flags);
  for (const [key, flag] of Object.entries(flags)) {
    assertIdentifier(key);
    const scalar = (item: unknown): boolean => typeof item === "number" && Number.isFinite(item)
      || typeof item === "string" && !/[\p{Cc}\p{Cs}]/u.test(item);
    if (!(typeof flag === "boolean" || scalar(flag) || Array.isArray(flag) && flag.every(scalar))) {
      throw new TypeError("Invalid invocation flag value.");
    }
  }
}

const reservedLabel = /^[^\S\n]*(?:outcome|hint|reminder|instruction|error|issue|why|doctor(?: argv)?|continuation(?: argv)?|secondary|effect|recovery|details|notice|artifact):/i;
const reservedLabelsInText = new RegExp(reservedLabel, "gim");

/** Whether a physical line begins with a delivery-owned label, ignoring case and leading whitespace. */
export function isReservedLabelLine(line: string): boolean {
  return reservedLabel.test(line);
}

/** The handler's primary body, trimmed and quoted for delivery, before stream framing. */
export function printedPrimaryText(value: unknown): string {
  if (typeof value !== "string" || /[\p{Cc}\p{Cs}\p{Zl}\p{Zp}]/u.test(value.replaceAll("\n", "")))
    throw new ContractError("Primary text contains controls or is not text.");
  return value.trimEnd().replace(reservedLabelsInText, "| $&");
}
