import type { Invocation } from "./commands.js";
import type { Brand } from "./internal/brand.js";
import { makeBinaryRequest } from "./internal/binary.js";
import { assertFields, assertInvocation, assertRecord, assertSerializedLimit, contractCheck, frozenJson, neutralizeReservedLabels, serializedJson } from "./internal/validation.js";
import { bytes, count } from "./values.js";
import { protocolLimits } from "./results.js";
import type { ArtifactPath, Bytes, Count, JsonData, JsonValue, Sha256 } from "./values.js";

/** Dataset total, not the number remaining after a cursor. */
export type Total = { readonly kind: "known"; readonly count: Count } | { readonly kind: "unknown"; readonly count?: never };
/** A complete result cannot promise more; any truncation must carry a read-only route. */
export type Omission =
  | { readonly truncated: false; readonly returned: Count; readonly total: Total; readonly reveal?: never }
  | { readonly truncated: true; readonly returned: Count; readonly total: Total; readonly reveal: Invocation<"read"> };
export type Page<Item> = { readonly items: readonly JsonData<Item>[]; readonly omission: Omission };

/** Accepts an already-paged source; it never loads an entire dataset to slice it. */
export function page<Item>(source: {
  readonly items: readonly JsonData<Item>[];
  readonly total: Total;
} & (
  | { readonly more: false; readonly reveal?: never }
  | { readonly more: true; readonly reveal: Invocation<"read"> }
)): Page<Item> {
  return contractCheck(() => {
    const snapshot = frozenJson(source);
    assertRecord(snapshot);
    if (typeof snapshot.more !== "boolean") throw new TypeError("Page more must be boolean.");
    assertFields(snapshot, ["items", "total", "more", ...(snapshot.more ? ["reveal"] : [])]);
    if (!Array.isArray(snapshot.items)) throw new TypeError("Page items must be an already-paged array.");
    const returned = count(snapshot.items.length);
    assertRecord(snapshot.total);
    if (snapshot.total.kind === "known") {
      assertFields(snapshot.total, ["kind", "count"]);
      const total = count(snapshot.total.count);
      if (total < returned || snapshot.more && total === returned) {
        throw new TypeError("Page total contradicts the returned count or more marker.");
      }
    } else if (snapshot.total.kind === "unknown") {
      assertFields(snapshot.total, ["kind"]);
    } else {
      throw new TypeError("Invalid page total kind.");
    }
    let omission: Omission;
    if (snapshot.more) {
      assertInvocation(snapshot.reveal, "read");
      omission = { truncated: true, returned, total: snapshot.total, reveal: snapshot.reveal as Invocation<"read"> };
    } else {
      omission = { truncated: false, returned, total: snapshot.total };
    }
    return Object.freeze({ items: snapshot.items, omission: Object.freeze(omission) });
  });
}

/** Builds the page that fits the output budget: the longest prefix of the candidate
 * rows whose rendering, as compact JSON and as the command prints it, leaves
 * protocolLimits.pageReserve for the envelope, guidance and outcome around it,
 * including the continuation for the actual cut. A row too large for any page becomes
 * an Elision carrying its detail read, so a page always holds at least one row and
 * the next-page command survives delivery of its page. A response carrying more than
 * the page passes a smaller budget. */
export function fitPage<Item>(source: {
  /** Candidate rows in order, already limited by the caller's row limit. */
  readonly items: readonly JsonData<Item>[];
  readonly total: Total;
  /** Whether the dataset continues after the last candidate row. */
  readonly more: boolean;
  /** The read that continues after `returned` of these rows; built only to measure or return a cut page. */
  readonly reveal: (returned: Count) => Invocation<"read">;
  /** The read that returns one row alone. */
  readonly detail: (item: JsonData<Item>) => Invocation<"read">;
  /** The page as the command's text renderer prints it. Omitted: indented JSON, as the default renderer prints a page that is the whole data. */
  readonly text?: (page: Page<Item | Elision>) => string;
  /** The CLI's output budget. Omitted: protocolLimits.defaultOutput. */
  readonly budget?: Bytes;
}): Page<Item | Elision> {
  return contractCheck(() => {
    const budget = bytes(source.budget ?? protocolLimits.defaultOutput);
    if (budget < protocolLimits.minimumOutput) throw new TypeError(`Page budget must be at least ${protocolLimits.minimumOutput} bytes.`);
    if (typeof source.reveal !== "function" || typeof source.detail !== "function") throw new TypeError("Page reveal and detail must be functions.");
    if (typeof source.more !== "boolean") throw new TypeError("Page more must be boolean.");
    if (source.text !== undefined && typeof source.text !== "function") throw new TypeError("Page text must be a renderer function.");
    const room = budget - protocolLimits.pageReserve;
    const render = source.text ?? ((value: Page<Item | Elision>): string => JSON.stringify(value, null, 2));
    const encoder = new TextEncoder();
    // Measure text as delivery prints it: reserved labels gain a "| " prefix.
    const size = (value: Page<Item | Elision>): number => Math.max(encoder.encode(JSON.stringify(value)).byteLength,
      encoder.encode(neutralizeReservedLabels(render(value))).byteLength);
    const candidates = frozenJson(source.items) as readonly JsonData<Item>[];
    if (!Array.isArray(candidates)) throw new TypeError("Page items must be an already-paged array.");
    const rowsTotal = candidates.length;
    // A continuation exists only for a real cut: rows remain, or the dataset continues.
    const build = (rows: readonly JsonData<Item | Elision>[]): Page<Item | Elision> => page<Item | Elision>({ items: rows, total: source.total,
      ...(source.more || rows.length < rowsTotal ? { more: true as const, reveal: source.reveal(count(rows.length)) } : { more: false as const }) });
    // No candidate rows is a terminal page: a continuation after zero rows could never advance.
    if (rowsTotal === 0) return page<Item | Elision>({ items: [], total: source.total, more: false });
    if (!source.more) {
      const whole = build(candidates);
      if (size(whole) <= room) return whole;
    }
    // Rows alone grow monotonically: bisect on them for the most rows that could fit. A row
    // that stops the growth and cannot fit even alone stands in as an elision, and growth resumes.
    const rows: JsonData<Item | Elision>[] = [...candidates];
    const rowsOnly = (returned: number): number => size({ items: rows.slice(0, returned), omission: { truncated: false, returned: count(returned), total: source.total } } as Page<Item | Elision>);
    let fitting = 0;
    // A first row elided for its continuation restarts the growth once: the terminal page may now fit.
    for (let attempt = 0; attempt < 2; attempt++) {
    fitting = 0;
    for (;;) {
      let low = fitting, high = rowsTotal;
      while (low < high) {
        const middle = Math.ceil((low + high) / 2);
        if (rowsOnly(middle) <= room) low = middle; else high = middle - 1;
      }
      fitting = low;
      const blocking = candidates[fitting];
      if (fitting >= rowsTotal || rows[fitting] !== blocking || blocking === undefined) break;
      const alone = { items: [blocking], omission: { truncated: false, returned: count(1), total: source.total } } as Page<Item | Elision>;
      if (size(alone) <= room) break;
      rows[fitting] = elision(blocking, source.detail(blocking));
    }
    // A continuation's size varies by cut: step down to the first actual page that fits.
    for (let returned = Math.max(fitting, 1); returned >= 1; returned--) {
      const candidate = build(rows.slice(0, returned));
      if (size(candidate) <= room) return candidate;
    }
    // The page always holds its first row, elided when even it cannot fit beside its continuation.
    if (rows[0] !== candidates[0]) break;
    rows[0] = elision(candidates[0], source.detail(candidates[0]!));
    }
    return build(rows.slice(0, 1));
  });
}
function elision(value: unknown, reveal: Invocation<"read">): Elision {
  assertInvocation(reveal, "read");
  // The elision must be small enough to stand in for its row on any page.
  try { assertSerializedLimit(reveal, protocolLimits.references); }
  catch { throw new TypeError(`A page row's detail read exceeds ${protocolLimits.references} serialized bytes.`); }
  return Object.freeze({ elided: true as const, bytes: bytes(new TextEncoder().encode(serializedJson(value)).byteLength), reveal });
}

/** A value withheld from a response because it exceeded the caller's limit. bytes is the
 * omitted value's serialized UTF-8 JSON size; reveal is the read that returns it. */
export type Elision = { readonly elided: true; readonly bytes: Bytes; readonly reveal: Invocation<"read"> };
/** Returns a detached frozen copy of value when its serialized JSON fits maxBytes, otherwise
 * an Elision. The kernel measures the size; a caller cannot claim one. */
export function elide<Value>(value: JsonData<Value>, options: { readonly maxBytes: Bytes; readonly reveal: Invocation<"read"> }): JsonData<Value> | Elision {
  return contractCheck(() => {
    const checked = frozenJson(options);
    assertRecord(checked);
    assertFields(checked, ["maxBytes", "reveal"]);
    const maxBytes = bytes(checked.maxBytes);
    assertInvocation(checked.reveal, "read");
    const size = bytes(new TextEncoder().encode(serializedJson(value)).byteLength);
    if (size <= maxBytes) return frozenJson(value);
    return Object.freeze({ elided: true as const, bytes: size, reveal: checked.reveal as Invocation<"read"> });
  });
}

/** Only delivery can create manifests after an atomic, policy-checked write. */
export type ArtifactManifest = Brand<"ArtifactManifest"> & {
  readonly path: ArtifactPath;
  readonly format: "json" | "text" | "binary";
  readonly mediaType: string;
  readonly bytes: Bytes;
  readonly sha256: Sha256;
  readonly reason: "stdout_budget_exceeded" | "diagnostics_exceeded" | "explicit_out" | "binary_request";
  readonly contains: "response" | "data" | "binary";
};
type PayloadShape<Data> =
  | { readonly kind: "inline"; readonly data: Data; readonly artifact?: never; readonly summary?: never; readonly spill?: never }
  | { readonly kind: "artifact"; readonly summary: JsonValue; readonly artifact: ArtifactManifest; readonly data?: never;
      /** Present exactly for automatic spills: the attempted complete stdout plus stderr
       * in the requested format, and the run budget it exceeded. The manifest's bytes
       * describe the written artifact, which may use a different representation. */
      readonly spill?: { readonly format: "text" | "json"; readonly inlineBytes: Bytes; readonly maxBytes: Bytes } };
/** Preserves an application's DTO shape while excluding values JSON cannot represent. */
export type Payload<Data> = PayloadShape<JsonData<Data>>;
/** Framework payload with an anchored JSON value; no recursive DTO projection is needed. */
export type AnyPayload = PayloadShape<JsonValue>;

/** Applied to automatic spill and --out alike; canonical paths must avoid forbidden roots.
 * The kernel creates a missing directory and its ancestors when an artifact is needed. */
export type ArtifactPolicy = {
  readonly directory: string;
  /** Resolve roots and destination ancestors through symlinks before checking containment. */
  readonly forbiddenRoots: readonly string[];
};

/** Finite bytes are never JSON data or a streaming source. The constructor validates
 * media type/basename/JSON summary and snapshots bytes before retaining the request.
 */
type BinaryRequestShape<Summary> = Brand<"BinaryArtifactRequest"> & {
  readonly bytes: Uint8Array;
  readonly mediaType: string;
  readonly basename: string;
  readonly summary: Summary;
};
export type BinaryArtifactRequest<Summary> = BinaryRequestShape<JsonData<Summary>>;
export type AnyBinaryArtifactRequest = BinaryRequestShape<JsonValue>;
export function binaryArtifact<Summary>(request: {
  readonly bytes: Uint8Array;
  readonly mediaType: string;
  readonly basename: string;
  readonly summary: JsonData<Summary>;
}): BinaryArtifactRequest<Summary> { return contractCheck(() => makeBinaryRequest<Summary>(request)); }
/** Immutable, canonical, app-free value that delivery prepares from the policy captured
 * before release, only when an artifact is actually needed. */
export type ResolvedArtifactPolicy = Readonly<ArtifactPolicy> & Brand<"ResolvedArtifactPolicy">;
