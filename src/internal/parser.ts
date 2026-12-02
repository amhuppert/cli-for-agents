import type { RegistryNode } from "./registry.js";
import { checkCaller, invalidInput, isName, scalar, UsageIssuesError } from "./input-model.js";
import { protocolLimits } from "../results.js";
import type { CheckedInput, FlagEntry } from "./input-model.js";

/** json is the production selection. explicitJson is defined only for exactly one
 * syntactically valid --json[=true|false] before --, so a test harness can detect a
 * contradiction without inventing a duplicate flag. */
function editDistance(a: string, b: string): number {
  let row = Array.from({ length: b.length + 1 }, (_, index) => index);
  for (let i = 1; i <= a.length; i++) {
    const next = [i];
    for (let j = 1; j <= b.length; j++) next[j] = Math.min(row[j]! + 1, next[j - 1]! + 1, row[j - 1]! + (a[i - 1] === b[j - 1] ? 0 : 1));
    row = next;
  }
  return row[b.length]!;
}
/** Accepted flags an unknown one resembles: a guess usually keeps the noun (--expected-revision
 * for --if-revision) or is a near miss in spelling. At most three, the closest first; the
 * generic "file" suffix alone is no resemblance. */
function similarFlags(unknown: string, accepted: readonly string[]): string[] {
  const words = (name: string): string[] => name.split("-").filter(word => word.length > 2 && word !== "file");
  const mine = new Set(words(unknown));
  return accepted.map(name => ({ name, shared: words(name).filter(word => mine.has(word)).length, distance: editDistance(unknown, name) }))
    .filter(candidate => candidate.shared > 0 || unknown.length >= 4 && candidate.distance <= 2)
    .sort((a, b) => b.shared - a.shared || a.distance - b.distance || a.name.localeCompare(b.name))
    .slice(0, 3).map(candidate => `--${candidate.name}`);
}

/** An argv token as the caller typed it, quoted and escaped so it is one readable token:
 * every control, separator or lone surrogate becomes \uXXXX, and it is cut to 64 code points. */
function echoToken(token: string, limit = 64): string {
  const characters = Array.from(token);
  const cut = characters.length > limit ? `${characters.slice(0, limit).join("")}…` : token;
  return JSON.stringify(cut).replace(/[\p{Cc}\p{Cs}\u2028\u2029]/gu, character => `\\u${character.charCodeAt(0).toString(16).padStart(4, "0")}`);
}
function fits(message: string): boolean { return new TextEncoder().encode(JSON.stringify(message)).byteLength <= protocolLimits.diagnosticSummary; }
export type FormatObservation = { readonly json: boolean; readonly explicitJson: boolean | undefined };
export type TokenResolution = FormatObservation & (
  | { readonly kind: "offline"; readonly route: "help" | "version" | "exit-codes"; readonly path: string }
  | { readonly kind: "leaf"; readonly node: RegistryNode; readonly input: CheckedInput });

function tokenValue(definition: FlagEntry["definition"]["value"], token: string | boolean, label: string, path: readonly string[]): string | number | boolean {
  try {
    if (definition.kind === "integer") {
      if (typeof token !== "string" || !/^[+-]?[0-9]+$/.test(token)) throw new TypeError("Expected an integer token.");
      return scalar(definition, Number(token));
    }
    if (definition.kind === "boolean") {
      if (token === true || token === "true") return true;
      if (token === false || token === "false") return false;
      throw new TypeError("Expected a boolean token.");
    }
    return scalar(definition, token);
  } catch (error) { if (!(error instanceof TypeError)) throw error; throw invalidInput(definition, label, path); }
}

/** Globals may surround route tokens; command-specific flags follow the leaf.
 * Retain format before reporting any refusal. Keep scanning after lexical errors
 * so option ordering cannot change error representation; never scan past --. */
/** `selectedJson` is a caller's format selection (runForTest), which --out acceptance honors like --json. */
export function parseTokens(nodes: Readonly<Record<string, RegistryNode>>, argv: readonly string[], retainFormat: (format: FormatObservation) => void = () => {}, selectedJson?: boolean): TokenResolution {
  if (!Array.isArray(argv) || argv.some(token => typeof token !== "string" || token.includes("\0"))) throw new TypeError("Expected argv string tokens.");
  const sharedFlags: Record<string, FlagEntry> = Object.create(null);
  const familyFlags = Object.values(nodes).find(candidate => candidate.model)?.model?.flags ?? {};
  for (const [name, entry] of Object.entries(familyFlags)) {
    if (entry.global || entry.help.source === "framework" && entry.help.kind === "boolean") sharedFlags[name] = entry;
  }
  let node = nodes[""]!; let options = true;
  let namedOffline: "version" | "exit-codes" | undefined;
  const positionals: string[] = [];
  const rawFlags: Record<string, (string | boolean)[]> = Object.create(null);
  let passthrough: readonly string[] | undefined;
  let scanError: TypeError | undefined;
  const rememberError = (error: unknown): void => {
    if (!(error instanceof TypeError)) throw error;
    scanError ??= error;
  };
  for (let index = 0; index < argv.length; index++) {
    try {
      const token = argv[index]!;
      if (options && token === "--") {
        if (node.model?.spec.passthrough) { passthrough = argv.slice(index + 1); break; }
        options = false; continue;
      }
      if (options && token.startsWith("--")) {
        const equals = token.indexOf("=");
        const name = token.slice(2, equals < 0 ? undefined : equals);
        const entry = (node.model?.flags ?? sharedFlags)[name];
        if (!entry && name === "out" && !node.model) throw new TypeError("--out is not accepted here: only a command's result can be saved. Put --out after the complete command path, or remove it for help, version and exit-codes.");
        if (!entry) {
          const help = [nodes[""]?.summary, node.path, "--help"].filter(Boolean).join(" ");
          const similar = similarFlags(name, Object.keys(node.model?.flags ?? sharedFlags));
          throw new TypeError(`Flag --${name} is not accepted here.${node.model ? "" : " Put command-specific flags after the complete command path."}${similar.length > 0 ? ` Similar: ${similar.join(", ")}.` : ""} Use ${help}.`);
        }
        const values = rawFlags[name] ??= [];
        if (equals >= 0) values.push(token.slice(equals + 1));
        else if (entry.help.kind === "boolean") values.push(true);
        else {
          const next = argv[index + 1];
          if (next === undefined || next.startsWith("--") || next.startsWith("-") && next !== "-" && !/^-[0-9]+$/.test(next)) throw new TypeError("Missing flag value; use equals for a leading dash.");
          index++;
          values.push(next);
        }
        continue;
      }
      if (options && token.startsWith("-") && token !== "-" && !/^-[0-9]+$/.test(token)) throw new TypeError("Unknown option token.");
      if (namedOffline) throw new TypeError("Unexpected token after offline route.");
      if (node.kind === "command" || node.kind === "validation") positionals.push(token);
      else if (!node.path && (token === "version" || token === "exit-codes")) namedOffline = token;
      else {
        // A malformed token such as "ticket start" must never join a path; it is
        // just another unknown command.
        const path = node.path ? `${node.path} ${token}` : token;
        const child = isName(token) ? nodes[path] : undefined;
        if (!child) {
          const children = Object.values(nodes).filter(candidate => candidate.path && candidate.path.split(" ").slice(0, -1).join(" ") === node.path).map(candidate => candidate.path).sort();
          const help = [nodes[""]!.summary, node.path, "--help"].filter(Boolean).join(" ");
          // The echo never costs the inventory: past the diagnostic limit each becomes its own
          // bounded issue, the token cut shorter if it must be and the commands split between issues.
          let cut = 64, unknown = `Unknown command path ${echoToken(token, cut)}. Use ${help}.`;
          while (!fits(unknown) && cut > 8) unknown = `Unknown command path ${echoToken(token, cut = Math.floor(cut / 2))}. Use ${help}.`;
          const whole = `${unknown} Commands: ${children.join(", ")}.`;
          if (fits(whole)) throw new TypeError(whole);
          const lists: string[][] = [];
          for (const child of children) {
            const current = lists.at(-1);
            if (current && fits(`${lists.length === 1 ? "Commands" : "More commands"}: ${[...current, child].join(", ")}.`)) current.push(child);
            else lists.push([child]);
          }
          throw new UsageIssuesError([{ code: "invalid_value", message: unknown },
            ...lists.map((list, index) => ({ code: "invalid_value", message: `${index === 0 ? "Commands" : "More commands"}: ${list.join(", ")}.` }))]);
        }
        node = child;
      }
    } catch (error) { rememberError(error); }
  }
  const bool = (name: string): boolean => Object.hasOwn(rawFlags, name) ? tokenValue({ kind: "boolean" }, rawFlags[name]![0]!, `flag --${name}`, ["flags", name]) === true : false;
  let json = false;
  try { json = bool("json"); } catch (error) { rememberError(error); }
  const formats = rawFlags["json"];
  const single = formats?.length === 1 ? formats[0] : undefined;
  const explicitJson = single === true || single === "true" ? true : single === "false" ? false : undefined;
  retainFormat({ json, explicitJson });
  if (scanError) throw scanError;
  for (const name of Object.keys(rawFlags)) {
    const entry = (node.model?.flags ?? sharedFlags)[name];
    if (!entry) throw new TypeError("Flag is not accepted by this route.");
    const definition = entry.definition;
    if (rawFlags[name]!.length > 1 && !definition.repeatable) throw new TypeError("Duplicate flag.");
  }
  const help = bool("help"); const version = bool("version");
  if (help && (version || namedOffline) || version && namedOffline && namedOffline !== "version") throw new TypeError("Conflicting offline routes.");
  // An offline route prints help or a catalog, never a result: a destination would be silently ignored.
  if ((help || version) && Object.hasOwn(rawFlags, "out")) throw new TypeError(`--out is not accepted with --${help ? "help" : "version"}: it prints offline text, not a result to save.`);
  if (help || version || namedOffline || !node.path && argv.length === 0) return { kind: "offline", route: help ? "help" : namedOffline ?? (version ? "version" : "help"), path: node.path, json, explicitJson };
  if (!node.model) throw new TypeError("A group requires a command or --help.");
  const callerFlags: Record<string, string | number | boolean | readonly (string | number | boolean)[]> = Object.create(null);
  const extra: { file?: string; out?: string; level?: string; passthrough?: readonly string[] } = {};
  const model = node.model;
  const selected = new Set<string>();
  for (const [name, tokens] of Object.entries(rawFlags)) {
    if (["help", "json", "version"].includes(name)) continue;
    const entry = model.flags[name]!;
    const values = tokens.map(token => tokenValue(entry.definition.value, token, `flag --${name}`, [entry.global ? "globals" : "flags", name]));
    if (entry.help.source === "selector") {
      if (values[0] !== true) throw new TypeError("Detail selectors must be selected, not negated.");
      selected.add(name);
    } else if (name === "file" || name === "out") extra[name] = values[0] as string;
    else callerFlags[name] = entry.definition.repeatable ? values : values[0]!;
  }
  if (selected.size) {
    const matches = Object.entries(model.selectors).filter(([, set]) => set.every(name => selected.has(name)));
    const mostSpecific = matches.filter(([, set]) => !matches.some(([, other]) => other.length > set.length && set.every(name => other.includes(name))));
    if (mostSpecific.length !== 1 || mostSpecific[0]![1].length !== selected.size) throw new TypeError("Ambiguous or incomplete detail selector set.");
    extra.level = mostSpecific[0]![0];
  }
  const args: Record<string, string | number | boolean | readonly (string | number | boolean)[]> = Object.create(null);
  let offset = 0;
  for (const arg of model.spec.args) {
    if (arg.variadic) { args[arg.name] = positionals.slice(offset).map(value => tokenValue(arg.value, value, `argument <${arg.name}>`, ["args", arg.name])); offset = positionals.length; }
    else if (offset < positionals.length) args[arg.name] = tokenValue(arg.value, positionals[offset++]!, `argument <${arg.name}>`, ["args", arg.name]);
  }
  if (offset < positionals.length) throw new TypeError("Unexpected positional argument.");
  if (passthrough !== undefined) extra.passthrough = passthrough;
  return { kind: "leaf", node, input: checkCaller(model, { args, flags: callerFlags, ...extra }, false,
    { json: selectedJson ?? json, validation: node.kind === "validation" }), json, explicitJson };
}
