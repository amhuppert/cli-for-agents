import type { CommandSpec } from "../commands.js";
import type { Argument, Flag } from "../input.js";
import type { HelpFlag } from "../runtime/index.js";
import { protocolLimits, type Issue } from "../results.js";
import { bytes, id } from "../values.js";
import type { Bytes } from "../values.js";
import { assertFields, assertIdentifier, assertInvocation, assertRecord, assertSerializedLimit, assertText, frozenJson } from "./validation.js";

export const frameworkFlags = Object.freeze({ help: "boolean", json: "boolean", version: "boolean", out: "value", file: "value" } as const);
/** Retains input identity across the synchronous parser's refusal boundary. */
export class InputValidationError extends TypeError {
  readonly issue: Issue;
  constructor(label: string, path: readonly string[], message = `Missing required ${label}.`) {
    super(message);
    this.issue = Object.freeze({ code: "invalid_value", message: this.message, path: Object.freeze([...path]) });
  }
}
/** A refusal whose explanation needs more than one bounded issue. */
export class UsageIssuesError extends TypeError {
  constructor(readonly issues: readonly [Issue, ...Issue[]]) { super(issues[0].message); }
}
export function isName(token: string): boolean {
  return /^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$/.test(token);
}
export function checkName(name: string): void {
  if (!isName(name)) throw new TypeError("Invalid name spelling.");
}
export function checkPath(path: string): void {
  assertText(path);
  for (const token of path.split(" ")) checkName(token);
  if (["help", "version", "exit-codes"].includes(path.split(" ")[0]!)) throw new TypeError("Reserved command route.");
}

export function scalar(value: HelpFlag["value"], input: unknown): string | number | boolean {
  switch (value.kind) {
    case "boolean": if (typeof input === "boolean") return input; break;
    case "integer": if (typeof input === "number" && Number.isSafeInteger(input)
      && (value.min === undefined || input >= value.min) && (value.max === undefined || input <= value.max)) return Object.is(input, -0) ? 0 : input; break;
    case "string": if (typeof input === "string" && (value.minLength === undefined || input.length >= value.minLength)
      && (value.maxLength === undefined || input.length <= value.maxLength)) return input; break;
    case "enum": if (typeof input === "string" && value.values.includes(input)) return input; break;
    case "pattern": if (typeof input === "string" && new RegExp(value.pattern, "u").test(input)) return input; break;
    case "url": if (typeof input === "string") { try { new URL(input); return input; } catch { /* refusal below */ } } break;
    case "id": if (typeof input === "string") return id(value.domain, input); break;
    case "output-path":
    case "file": if (typeof input === "string" && input.length > 0 && !input.includes("\0")) return input; break;
  }
  throw new TypeError("Input does not match its declared value kind or bounds.");
}
/** What a declared value accepts, from the declaration alone. */
export function expectedValue(value: HelpFlag["value"]): string {
  switch (value.kind) {
    case "integer": return `a safe integer${value.min === undefined ? "" : ` >= ${value.min}`}${value.max === undefined ? "" : ` <= ${value.max}`}`;
    case "string": return `text${value.minLength === undefined ? "" : ` with length >= ${value.minLength}`}${value.maxLength === undefined ? "" : ` with length <= ${value.maxLength}`}`;
    case "enum": return `one of ${value.values.map(item => JSON.stringify(item)).join(", ")}`;
    case "pattern": return value.description;
    case "boolean": return "true or false";
    case "url": return "an absolute URL";
    case "id": return `a valid ${value.domain} identifier`;
    case "file": case "output-path": return "a nonempty file path";
  }
}
/** Diagnostics describe declarations, never caller values (which may be secrets). */
export function invalidInput(value: HelpFlag["value"], label: string, path: readonly string[]): InputValidationError {
  const expected = expectedValue(value);
  const fits = (text: string): boolean => new TextEncoder().encode(JSON.stringify(text)).byteLength <= protocolLimits.diagnosticSummary;
  let message = `Invalid ${label}; expected ${expected}.`;
  if (!fits(message)) message = `Invalid ${label}; see --help for the accepted ${value.kind} values.`;
  if (!fits(message)) message = "Invalid input; see its issue path and --help for the accepted values.";
  return new InputValidationError(label, path, message);
}
function callerValue(value: HelpFlag["value"], input: unknown, label: string, path: readonly string[]): string | number | boolean {
  try { return scalar(value, input); }
  catch (error) { if (!(error instanceof TypeError)) throw error; throw invalidInput(value, label, path); }
}
function checkValue(value: Flag["value"]): void {
  assertRecord(value);
  const fields: Record<string, readonly string[]> = { boolean: [], string: ["minLength", "maxLength"], integer: ["min", "max"], enum: ["values"], pattern: ["pattern", "description"], url: [], file: ["maxBytes"], id: ["domain"] };
  if (!Object.hasOwn(fields, value.kind)) throw new TypeError("Unknown value kind.");
  assertFields(value, ["kind"], fields[value.kind]);
  switch (value.kind) {
    case "string":
      for (const n of [value.minLength, value.maxLength]) if (n !== undefined) bytes(n);
      if ((value.minLength ?? 0) > (value.maxLength ?? Infinity)) throw new TypeError("Invalid string bounds."); break;
    case "integer":
      for (const n of [value.min, value.max]) if (n !== undefined && !Number.isSafeInteger(n)) throw new TypeError("Invalid integer bounds.");
      if ((value.min ?? -Infinity) > (value.max ?? Infinity)) throw new TypeError("Invalid integer bounds."); break;
    case "enum":
      if (!Array.isArray(value.values) || !value.values.length || new Set(value.values).size !== value.values.length) throw new TypeError("Expected a nonempty unique enum inventory.");
      for (const item of value.values) assertText(item); break;
    case "pattern": assertText(value.description); if (typeof value.pattern !== "string") throw new TypeError("Invalid pattern."); try { new RegExp(value.pattern, "u"); } catch { throw new TypeError("Invalid pattern."); } break;
    case "file": bytes(value.maxBytes); break;
    case "id": assertIdentifier(value.domain); break;
  }
}
function checkInput(input: Argument | Flag, positional: boolean): void {
  assertRecord(input);
  assertFields(input, positional ? ["name", "description", "value"] : ["description", "value"], positional
    ? ["required", "default", "variadic"] : ["required", "default", "repeatable", "secret", "credential", "fileSource"]);
  assertText(input.description); checkValue(input.value);
  if (input.required !== undefined && typeof input.required !== "boolean") throw new TypeError("Invalid required marker.");
  const f = input as Flag;
  const a = input as Argument;
  for (const marker of [f.repeatable, f.secret, a.variadic]) if (marker !== undefined && marker !== true) throw new TypeError("Invalid input marker.");
  const many = f.repeatable || a.variadic;
  if (positional && input.value.kind === "boolean" || many && ["boolean", "file"].includes(input.value.kind)) throw new TypeError("Invalid repeated/positional value kind.");
  if (f.fileSource !== undefined) {
    assertRecord(f.fileSource); assertFields(f.fileSource, ["maxBytes"]); bytes(f.fileSource.maxBytes);
    if (input.value.kind !== "string" || many || f.secret) throw new TypeError("Invalid derived file source.");
  }
  if (f.credential !== undefined) {
    assertRecord(f.credential); assertFields(f.credential, ["env"]);
    if (typeof f.credential.env !== "string" || !/^[A-Za-z_][A-Za-z0-9_]*$/.test(f.credential.env)
      || !f.secret || input.value.kind !== "string" || many || f.fileSource) throw new TypeError("Invalid credential fallback.");
  }
  if (Object.hasOwn(input, "default")) {
    if (input.required === true || many || input.value.kind === "file" || f.secret || f.fileSource) throw new TypeError("Invalid default combination.");
    scalar(input.value, input.default);
  }
}
export function checkFlags(flags: Readonly<Record<string, Flag>>): void {
  assertRecord(flags);
  const used = new Set<string>();
  for (const [name, flag] of Object.entries(flags)) {
    checkName(name); checkInput(flag, false);
    for (const key of [name, ...(flag.fileSource ? [`${name}-file`] : [])]) {
      if (Object.hasOwn(frameworkFlags, key) || used.has(key)) throw new TypeError("Reserved flag or generated name collision.");
      used.add(key);
    }
  }
}
type ModelFlag = Omit<Flag, "value"> & { readonly value: HelpFlag["value"] };
export type FlagEntry = {
  readonly help: HelpFlag;
  readonly definition: ModelFlag;
  readonly target: string;
  readonly global: boolean;
};
export type InputModel = {
  readonly spec: CommandSpec;
  readonly flags: Readonly<Record<string, FlagEntry>>;
  readonly selectors: Readonly<Record<string, readonly string[]>>;
};

/** One inventory supplies parser tokens, help descriptors and invocation checks. */
export function inputModel(spec: CommandSpec, globals: Readonly<Record<string, Flag>>): InputModel {
  checkFlags(spec.flags); checkFlags(globals);
  if (!Array.isArray(spec.args)) throw new TypeError("Expected finite argument inventory.");
  const names = new Set<string>(); let optional = false;
  spec.args.forEach((arg, index) => {
    checkInput(arg, true); checkName(arg.name);
    if (names.has(arg.name)) throw new TypeError("Duplicate argument name."); names.add(arg.name);
    const required = arg.required !== false && arg.default === undefined;
    if (optional && required) throw new TypeError("Required argument follows optional argument.");
    optional ||= !required;
    if (arg.variadic && index !== spec.args.length - 1) throw new TypeError("Variadic must be final.");
  });
  const entries: Record<string, FlagEntry> = Object.create(null);
  const add = (name: string, definition: ModelFlag, source: HelpFlag["source"], target = name, global = false): void => {
    if (Object.hasOwn(entries, name)) throw new TypeError("Generated/global/domain name collision.");
    const v = definition.value;
    entries[name] = Object.freeze({ definition: frozenJson(definition), target, global, help: frozenJson<HelpFlag>({ name, description: definition.description,
      kind: v.kind === "boolean" ? "boolean" : "value", source, required: definition.required === true,
      repeatable: definition.repeatable === true, value: v,
      ...(definition.fileSource ? { fileAlternative: { name: `${name}-file`, maxBytes: definition.fileSource.maxBytes } } : {}),
      ...(definition.credential ? { credentialEnv: definition.credential.env } : {}), ...(v.kind !== "boolean" ? { valuePlaceholder: `<${v.kind === "file" || v.kind === "output-path" ? "path" : v.kind}>` } : {}),
      ...(v.kind === "enum" ? { choices: v.values } : {}), ...(definition.default !== undefined ? { default: definition.default } : {}) }) });
  };
  for (const [flags, global] of [[globals, true], [spec.flags, false]] as const) for (const [name, flag] of Object.entries(flags)) {
    add(name, flag, global ? "global" : "domain", name, global);
    if (flag.fileSource) add(`${name}-file`, { description: `Read ${name} from a file or stdin (-).`, value: { kind: "file", maxBytes: flag.fileSource.maxBytes } }, "file", name, global);
  }
  const selectors: Record<string, readonly string[]> = Object.create(null);
  if (spec.levels !== undefined) {
    if (spec.effects !== "read") throw new TypeError("Only reads declare levels.");
    assertRecord(spec.levels);
    for (const [level, declaration] of Object.entries(spec.levels)) {
      checkName(level); assertRecord(declaration); assertFields(declaration, ["output"], ["selectors"]);
      if (!["bounded", "artifact-eligible"].includes(declaration.output)) throw new TypeError("Invalid level output.");
      const set = declaration.selectors ?? [level];
      if (!Array.isArray(set) || set.length === 0 || new Set(set).size !== set.length) throw new TypeError("Invalid selector inventory.");
      for (const name of set) {
        checkName(name);
        if (Object.hasOwn(frameworkFlags, name)) throw new TypeError("Reserved selector.");
        if (entries[name]?.help.source !== "selector") add(name, { description: `Select ${level} detail.`, value: { kind: "boolean" } }, "selector");
      }
      for (const previous of Object.values(selectors)) {
        const subset = set.every(n => previous.includes(n)); const superset = previous.every(n => set.includes(n));
        if (subset && superset || !subset && !superset && set.some(n => previous.includes(n))) throw new TypeError("Ambiguous selector sets.");
      }
      selectors[level] = Object.freeze([...set]);
    }
  }
  if (spec.payload !== undefined) {
    assertRecord(spec.payload); assertFields(spec.payload, spec.effects === "write" ? ["maxBytes", "validatePath", "examples"] : ["maxBytes", "examples"], ["schema", "textInput"]);
    bytes(spec.payload.maxBytes);
    if (!Array.isArray(spec.payload.examples) || !spec.payload.examples.length) throw new TypeError("Payloads require examples.");
    for (const example of spec.payload.examples) {
      assertRecord(example); assertFields(example, ["payload", "why"]); assertText(example["why"]);
      // An example the command would refuse as too large documents nothing.
      if (new TextEncoder().encode(JSON.stringify(example["payload"])).byteLength > spec.payload.maxBytes) throw new TypeError("Payload example exceeds the payload byte limit.");
    }
    try { assertSerializedLimit(spec.payload.examples, protocolLimits.payloadExamples); }
    catch { throw new TypeError(`Payload examples exceed ${protocolLimits.payloadExamples} serialized bytes together.`); }
    // Membership and parsing are checked once the whole CLI is registered.
    if (spec.payload.schema !== undefined) {
      try { assertInvocation(spec.payload.schema, "read"); } catch { throw new TypeError("Payload schema must be a read invocation."); }
    }
    if (spec.effects === "write") checkPath(spec.payload.validatePath);
    const text = spec.payload.textInput;
    if (text !== undefined) {
      assertRecord(text); assertFields(text, ["flag", "field", "description"]);
      checkName(text.flag); assertText(text.field); assertText(text.description);
      if (Object.hasOwn(frameworkFlags, text.flag)) throw new TypeError("Reserved payload text flag.");
      add(text.flag, { description: text.description, value: { kind: "string", maxLength: spec.payload.maxBytes }, fileSource: { maxBytes: spec.payload.maxBytes } }, "payload");
      add(`${text.flag}-file`, { description: `Read ${text.flag} from a file or stdin (-).`, value: { kind: "file", maxBytes: spec.payload.maxBytes } }, "payload");
    }
    add("file", { description: "Read structured payload from a file or stdin (-).", value: { kind: "file", maxBytes: spec.payload.maxBytes }, required: text === undefined }, "payload");
  }
  for (const name of ["help", "json", "version"] as const) add(name, { description: `${name} output.`, value: { kind: "boolean" } }, "framework");
  // Every read can save its JSON data; a payload write's check is a read; an export saves its result.
  if (spec.effects === "read" || spec.payload !== undefined || spec.output !== undefined) {
    add("out", { description: outDescription(spec, selectors), value: { kind: "output-path" } }, "framework");
  }
  return Object.freeze({ spec, flags: Object.freeze(entries), selectors: Object.freeze(selectors) });
}

/** A selection whose large result is planned: the command declares `output`, or the
 * selected level is artifact-eligible. Only such a selection saves its text with --out. */
export function artifactEligible(spec: CommandSpec, level: string | undefined): boolean {
  return spec.output !== undefined || level !== undefined && spec.levels?.[level]?.output === "artifact-eligible";
}
/** The flag spelling that selects each artifact-eligible level, for help and refusals. */
function eligibleSelections(spec: CommandSpec, selectors: Readonly<Record<string, readonly string[]>>): string[] {
  return Object.entries(spec.levels ?? {}).filter(([, level]) => level.output === "artifact-eligible")
    .map(([level]) => (selectors[level] ?? [level]).map(name => `--${name}`).join(" "));
}
const outDestination = " Relative paths resolve inside the artifact directory, which is created when needed; absolute paths must stay inside it. The parent directory must exist. An existing file there is replaced.";
/** A validation twin's --out: an ordinary read that saves its JSON data. */
export const checkOutDescription = `With --json, save the JSON data to this file instead of printing it. Text output is not saved.${outDestination}`;
function outDescription(spec: CommandSpec, selectors: Readonly<Record<string, readonly string[]>>): string {
  const destination = outDestination;
  // A payload write's check shares this flag: name what each saves.
  const check = spec.effects === "write" && spec.payload ? ` Its check ${JSON.stringify(spec.payload.validatePath)} saves its JSON data with --json.` : "";
  if (spec.output === "binary") return `Save the exported bytes to this file.${check}${destination}`;
  if (spec.output === "artifact-eligible") return `Save the result to this file instead of printing it: its text rendering, or its JSON data with --json.${check}${destination}`;
  if (spec.effects === "write") return `Only the check ${JSON.stringify(spec.payload?.validatePath)} accepts --out, with --json: it saves the check's JSON data to this file.${destination}`;
  const eligible = eligibleSelections(spec, selectors);
  return `With --json, save the JSON data to this file instead of printing it. ${eligible.length ? `Text is saved only with ${eligible.join(" or ")}.` : "Text output is not saved."}${destination}`;
}
function outRefusal(model: InputModel, validation: boolean): string {
  const spec = model.spec;
  if (spec.effects === "write" && !validation) return `--out is not accepted by ${JSON.stringify(spec.path)}: a write prints its receipt so its outcome is never only in a file.${spec.payload ? ` Its check ${JSON.stringify(spec.payload.validatePath)} accepts --json --out <path>.` : ""}`;
  const path = validation && spec.payload?.validatePath !== undefined ? spec.payload.validatePath : spec.path;
  const eligible = eligibleSelections(spec, model.selectors);
  const head = `--out on ${JSON.stringify(path)} saves JSON data: its text output is bounded and printed inline. Add --json`;
  const named = `${head}${eligible.length ? `, or select ${eligible.join(" or ")} to save that level's text` : ""}.`;
  // The --json recovery always survives: too many alternatives to name point at help instead.
  return new TextEncoder().encode(JSON.stringify(named)).byteLength <= protocolLimits.diagnosticSummary ? named
    : `${head}, or select an artifact-eligible level (see --help) to save its text.`;
}
export type InputSource = { readonly kind: "argument" | "flag" | "global" | "payload"; readonly name: string; readonly path: string; readonly maxBytes: Bytes };
export type CheckedInput = {
  readonly args: Readonly<Record<string, string | number | boolean | readonly (string | number | boolean)[]>>;
  readonly flags: Readonly<Record<string, string | number | boolean | readonly (string | number | boolean)[]>>;
  readonly globals: Readonly<Record<string, string | number | boolean | readonly (string | number | boolean)[]>>;
  readonly sources: readonly InputSource[];
  readonly credentials: readonly { readonly name: string; readonly env: string; readonly global: boolean; readonly required: boolean }[];
  readonly file?: string; readonly payloadText?: string; readonly level?: string; readonly out?: string; readonly passthrough?: readonly string[];
};

/** The route facts --out acceptance needs: the observed format, and whether the leaf is a validation twin. */
export type CallerRoute = { readonly json: boolean; readonly validation: boolean };
/** Checks caller/example records without reading a selected source or environment. */
export function checkCaller(model: InputModel, caller: object, suggestion: boolean, route: CallerRoute = { json: false, validation: false }): CheckedInput {
  const input = frozenJson(caller); assertRecord(input);
  assertFields(input, [], ["args", "flags", "file", "level", "out", "passthrough"]);
  const suppliedArgs = Object.hasOwn(input, "args") ? input["args"] : {}; const suppliedFlags = Object.hasOwn(input, "flags") ? input["flags"] : {};
  assertRecord(suppliedArgs); assertRecord(suppliedFlags);
  const resultArgs: Record<string, string | number | boolean | readonly (string | number | boolean)[]> = Object.create(null);
  const resultFlags: typeof resultArgs = Object.create(null); const globals: typeof resultArgs = Object.create(null);
  const sources: InputSource[] = []; const credentials: { name: string; env: string; global: boolean; required: boolean }[] = [];
  const resolveValue = (definition: Argument | ModelFlag, raw: unknown, required: boolean, label: string, path: readonly string[]): string | number | boolean | readonly (string | number | boolean)[] | undefined => {
    const many = (definition as Flag).repeatable || (definition as Argument).variadic;
    if (raw === undefined) {
      if (definition.default !== undefined) return scalar(definition.value, definition.default);
      if (required) throw new InputValidationError(label, path);
      return many ? [] : undefined;
    }
    if (many) {
      if (!Array.isArray(raw)) throw new TypeError("Expected repeated input array.");
      if (required && raw.length === 0) throw new InputValidationError(label, path);
      return raw.map(item => callerValue(definition.value, item, label, path));
    }
    return callerValue(definition.value, raw, label, path);
  };
  assertFields(suppliedArgs, [], model.spec.args.map(a => a.name));
  for (const arg of model.spec.args) {
    const resolved = resolveValue(arg, Object.hasOwn(suppliedArgs, arg.name) ? suppliedArgs[arg.name] : undefined, arg.required !== false && arg.default === undefined, `argument <${arg.name}>`, ["args", arg.name]);
    if (resolved !== undefined) resultArgs[arg.name] = resolved;
    if (arg.value.kind === "file" && typeof resolved === "string") sources.push({ kind: "argument", name: arg.name, path: resolved, maxBytes: arg.value.maxBytes });
  }
  assertFields(suppliedFlags, [], Object.keys(model.flags).filter(n => ["domain", "global", "file"].includes(model.flags[n]!.help.source) || n !== "file" && model.flags[n]!.help.source === "payload"));
  for (const [name, entry] of Object.entries(model.flags)) {
    if (!["domain", "global"].includes(entry.help.source)) continue;
    const def = entry.definition; const target = entry.global ? globals : resultFlags;
    const raw = Object.hasOwn(suppliedFlags, name) ? suppliedFlags[name] : undefined; const alternative = def.fileSource && Object.hasOwn(suppliedFlags, `${name}-file`) ? suppliedFlags[`${name}-file`] : undefined;
    if (suggestion && def.secret && raw !== undefined) throw new TypeError("Invocation cannot include secret flags.");
    if (raw !== undefined && alternative !== undefined) throw new TypeError("Inline and file inputs are exclusive.");
    if (alternative !== undefined) {
      const path = scalar({ kind: "file", maxBytes: def.fileSource!.maxBytes }, alternative) as string;
      sources.push({ kind: entry.global ? "global" : "flag", name, path, maxBytes: def.fileSource!.maxBytes }); continue;
    }
    if (raw === undefined && def.credential) {
      credentials.push({ name, env: def.credential.env, global: entry.global, required: def.required === true }); continue;
    }
    const resolved = resolveValue(def, raw, def.required === true, `flag --${name}${def.fileSource ? ` (or --${name}-file)` : ""}`, [entry.global ? "globals" : "flags", name]);
    if (resolved !== undefined) target[name] = resolved;
    if (def.value.kind === "file" && typeof resolved === "string") sources.push({ kind: entry.global ? "global" : "flag", name, path: resolved, maxBytes: def.value.maxBytes });
  }
  const extra: { file?: string; payloadText?: string; level?: string; out?: string; passthrough?: readonly string[] } = {};
  if (model.spec.payload) {
    const { textInput: text, maxBytes } = model.spec.payload;
    const inline = text && Object.hasOwn(suppliedFlags, text.flag) ? suppliedFlags[text.flag] : undefined;
    const textFile = text && Object.hasOwn(suppliedFlags, `${text.flag}-file`) ? suppliedFlags[`${text.flag}-file`] : undefined;
    if (text) {
      // A file may accompany one text form: the text then becomes its field of the file's object.
      if (inline !== undefined && textFile !== undefined) {
        throw new InputValidationError("payload source", ["file"], `Supply only one of --${text.flag} and --${text.flag}-file.`);
      }
      if (input["file"] === undefined && inline === undefined && textFile === undefined) {
        throw new InputValidationError("payload source", ["file"], `Supply --file, --${text.flag} or --${text.flag}-file; --file may accompany either text form.`);
      }
      if (inline !== undefined) {
        extra.payloadText = callerValue(model.flags[text.flag]!.definition.value, inline, `flag --${text.flag}`, ["flags", text.flag]) as string;
        if (new TextEncoder().encode(extra.payloadText).byteLength > maxBytes) {
          throw new InputValidationError(`flag --${text.flag}`, ["flags", text.flag], `Flag --${text.flag} exceeds the ${maxBytes}-byte limit.`);
        }
      } else if (textFile !== undefined) {
        const name = `${text.flag}-file`;
        const path = callerValue(model.flags[name]!.definition.value, textFile, `flag --${name}`, ["flags", name]) as string;
        sources.push({ kind: "payload", name, path, maxBytes });
      }
    } else if (input["file"] === undefined) throw new InputValidationError("payload file --file", ["file"]);
    if (input["file"] !== undefined) {
      extra.file = scalar({ kind: "file", maxBytes }, input["file"]) as string;
      sources.push({ kind: "payload", name: "file", path: extra.file, maxBytes });
    }
  } else if (input["file"] !== undefined) throw new TypeError("Unexpected payload file.");
  if (input["level"] !== undefined) {
    if (typeof input["level"] !== "string" || !Object.hasOwn(model.selectors, input["level"])) throw new TypeError("Unknown detail level.");
    extra.level = input["level"];
  }
  if (input["out"] !== undefined) {
    // Any read saves its JSON data; only a planned large selection saves its text.
    const readsData = route.json && (model.spec.effects === "read" || route.validation);
    // A check is an ordinary read: it never inherits its write's export declaration.
    const eligible = !route.validation && artifactEligible(model.spec, extra.level);
    if (!eligible && !readsData) throw new InputValidationError("flag --out", ["out"], outRefusal(model, route.validation));
    extra.out = scalar(model.flags["out"]!.definition.value, input["out"]) as string;
  }
  if (model.spec.passthrough) {
    const tokens = Object.hasOwn(input, "passthrough") ? input["passthrough"] : [];
    if (!Array.isArray(tokens) || tokens.some(t => typeof t !== "string")) throw new TypeError("Invalid passthrough tokens.");
    extra.passthrough = tokens;
  } else if (input["passthrough"] !== undefined) throw new TypeError("Undeclared passthrough.");
  if (sources.filter(s => s.path === "-").length > 1) throw new TypeError("Multiple stdin consumers are forbidden.");
  return frozenJson({ args: resultArgs, flags: resultFlags, globals, sources, credentials, ...extra });
}
