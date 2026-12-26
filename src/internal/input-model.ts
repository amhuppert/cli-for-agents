import type { CommandSpec } from "../commands.js";
import type { Argument, Flag } from "../input.js";
import type { HelpFlag } from "../runtime/index.js";
import { protocolLimits, type Issue } from "../results.js";
import { bytes, id } from "../values.js";
import type { Bytes } from "../values.js";
import { assertFields, assertIdentifier, assertInvocation, assertRecord, assertSerializedLimit, assertText, contractCheck, frozenJson } from "./validation.js";

export const frameworkFlags = Object.freeze({ help: "boolean", json: "boolean", version: "boolean", out: "value", file: "value" } as const);
/** Retains input identity across the synchronous parser's refusal boundary. */
export class InputValidationError extends TypeError {
  readonly issue: Issue;
  constructor(label: string, path: readonly string[], message = `Missing required ${label}.`) {
    super(message);
    this.issue = Object.freeze({ code: "invalid_value", message: this.message, path: Object.freeze([...path]) });
  }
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

// The parser works from the detached, inert declaration. Retain custom tests
// alongside snapshots without exposing an executable property in help or JSON.
const predicates = new WeakMap<object, (text: string) => boolean>();

/** A checked value whose acceptance test is supplied by the application. The
 * pattern is display text. Use the returned value directly in a flag or argument. */
export function matching(pattern: string, description: string, accepts: (text: string) => boolean) {
  return contractCheck(() => {
    assertText(pattern); assertText(description);
    if (typeof accepts !== "function") throw new TypeError("Expected a pattern predicate.");
    const value = Object.freeze({ kind: "pattern" as const, pattern, description });
    predicates.set(value, accepts);
    return value;
  });
}

export function retainPredicates(original: Readonly<Record<string, Flag>>, copy: Readonly<Record<string, Flag>>,
  args: readonly Argument[] = [], copiedArgs: readonly Argument[] = []): void {
  const retain = (source: Argument | Flag, target: Argument | Flag): void => {
    const accepts = predicates.get(source.value);
    if (accepts) predicates.set(target.value, accepts);
  };
  for (const [key, flag] of Object.entries(original)) retain(flag, copy[key]!);
  args.forEach((arg, i) => retain(arg, copiedArgs[i]!));
}

// Keep this grammar in step with ocaml/lib/pattern.ml. RegExp checks the
// range order and repeat bounds after screening for portable syntax.
function checkPattern(source: string): void {
  const invalid = (): never => { throw new TypeError("Invalid or unsupported pattern."); };
  if (/[^ -~]/u.test(source)) invalid();
  const atom = /(?:\\[dDsSwW^$.*+?()[\]{}|\\/]|\[\^?[^\[\]\\]+\]|[^\\^$*+?()[\]{}|])(?:[?*+]|\{([1-9]\d{0,2})(?:,([1-9]\d{0,2})?)?\})?/uy;
  for (let i = source.startsWith("^") ? 1 : 0; i < source.length; i = atom.lastIndex) {
    if (i === source.length - 1 && source[i] === "$") break;
    atom.lastIndex = i;
    const token = atom.exec(source);
    if (!token || token[0].startsWith("[^]") || Number(token[1]) > 255 || Number(token[2]) > 255) invalid();
  }
  try { new RegExp(source, "u"); } catch { invalid(); }
}

function absoluteUrl(value: string): boolean {
  const scheme = /^[a-z][a-z0-9+.\-]*:/i.exec(value)?.[0];
  if (!scheme || /[\s\p{Cc}\p{Cs}]/u.test(value)) return false;
  const web = /^(?:https?|ftp|wss?):$/i.test(scheme);
  if (!value.startsWith("//", scheme.length)) return !web;
  const authority = value.slice(scheme.length + 2).split(/[/?#]/, 1)[0]!;
  if (!authority) return !web;
  const address = authority.slice(authority.lastIndexOf("@") + 1);
  const parsed = /^(\[[a-f\d:.]+\]|[^:\[\]\\<>{}^|]+)(?::(\d*))?$/i.exec(address);
  if (!parsed || Number(parsed[2]) > 65535) return false;
  // Only delegate bracketed IPv6 syntax to the platform.
  if (parsed[1]!.startsWith("[")) {
    try { new URL("http://" + parsed[1]); } catch { return false; }
  }
  return true;
}

export function scalar(value: HelpFlag["value"], input: unknown): string | number | boolean {
  switch (value.kind) {
    case "boolean": if (typeof input === "boolean") return input; break;
    case "integer": if (typeof input === "number" && Number.isSafeInteger(input)
      && (value.min === undefined || input >= value.min) && (value.max === undefined || input <= value.max)) return Object.is(input, -0) ? 0 : input; break;
    case "string": if (typeof input === "string" && (value.minLength === undefined || input.length >= value.minLength)
      && (value.maxLength === undefined || input.length <= value.maxLength)) return input; break;
    case "enum": if (typeof input === "string" && value.values.includes(input)) return input; break;
    case "pattern": {
      const accepts = predicates.get(value);
      if (typeof input === "string" && (accepts ? accepts(input) === true : new RegExp(value.pattern, "u").test(input))) return input;
      break;
    }
    case "url": if (typeof input === "string" && absoluteUrl(input)) return input; break;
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
    case "pattern":
      assertText(value.description); assertText(value.pattern);
      if (!predicates.has(value)) checkPattern(value.pattern);
      break;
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
  /** What this leaf exports. A check is an ordinary read, whatever its write declares. */
  readonly output?: NonNullable<CommandSpec["output"]>;
  readonly outRefusal: string;
  readonly flags: Readonly<Record<string, FlagEntry>>;
  readonly selectors: Readonly<Record<string, readonly string[]>>;
};

function outputFlag(spec: CommandSpec, selectors: InputModel["selectors"], validation: boolean) {
  const eligible = Object.entries(selectors)
    .filter(([name]) => spec.levels?.[name]?.output === "artifact-eligible")
    .map(([, names]) => names.map(name => "--" + name).join(" ")).join(" or ");
  const twin = spec.effects === "write" ? spec.payload?.validatePath : undefined;
  const check = twin ? ` Its check "${twin}" saves its JSON data with --json.` : "";
  const path = validation ? twin : spec.path;
  const refusal = spec.effects === "write" && !validation
    ? `--out is not accepted by "${path}": a write prints its receipt so its outcome is never only in a file.` +
      (twin ? ` Its check "${twin}" accepts --json --out <path>.` : "")
    : `--out on "${path}" saves JSON data: its text output is bounded and printed inline. Add --json${eligible ? `, or select ${eligible} to save that level's text` : ""}.`;
  let description = "With --json, save the JSON data to this file instead of printing it. " +
    (eligible ? `Text is saved only with ${eligible}.` : "Text output is not saved.");
  if (!validation) {
    if (spec.output === "binary") description = "Save the exported bytes to this file." + check;
    else if (spec.output) description = "Save the result to this file instead of printing it: its text rendering, or its JSON data with --json." + check;
    else if (twin) description = `Only the check "${twin}" accepts --out, with --json: it saves the check's JSON data to this file.`;
  }
  description += " Relative paths resolve inside the artifact directory, which is created when needed; absolute paths must stay inside it. The parent directory must exist. An existing file there is replaced.";
  return { description, refusal };
}

/** One inventory supplies parser tokens, help descriptors and invocation checks. */
export function inputModel(spec: CommandSpec, globals: Readonly<Record<string, Flag>>, validation = false): InputModel {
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
    entries[name] = Object.freeze({ definition: v.kind === "pattern" ? definition : frozenJson(definition), target, global, help: frozenJson<HelpFlag>({ name, description: definition.description,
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
    assertRecord(spec.payload); assertFields(spec.payload, spec.effects === "write" ? ["maxBytes", "validatePath", "examples"] : ["maxBytes", "examples"], ["schema", "textInput", "combinedWhy"]);
    bytes(spec.payload.maxBytes);
    if (spec.payload.combinedWhy !== undefined) {
      assertText(spec.payload.combinedWhy);
      assertSerializedLimit(spec.payload.combinedWhy, protocolLimits.diagnosticSummary);
    }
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
  const out = outputFlag(spec, selectors, validation);
  if (spec.output || spec.effects === "read" || spec.payload) add("out", { description: out.description, value: { kind: "output-path" } }, "framework");
  return Object.freeze({ spec, ...(spec.output && !validation ? { output: spec.output } : {}), flags: Object.freeze(entries), selectors: Object.freeze(selectors), outRefusal: out.refusal });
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

/** Checks caller/example records without reading a selected source or environment. */
export function checkCaller(model: InputModel, caller: object, suggestion: boolean, jsonExport = false): CheckedInput {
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
    if (!jsonExport && !model.output && (!extra.level || model.spec.levels?.[extra.level]?.output !== "artifact-eligible")) {
      const message = new TextEncoder().encode(JSON.stringify(model.outRefusal)).length <= protocolLimits.diagnosticSummary
        ? model.outRefusal : "--out needs --json here. See --help.";
      throw new InputValidationError("out", ["out"], message);
    }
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
