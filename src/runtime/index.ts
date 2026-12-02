import type { Command, CommandSpec, CommandFamily, Flow, Group, Invocation, HelpSection, SkillReference, RelatedCommand } from "../commands.js";
import type { ArtifactPolicy } from "../disclosure.js";
import type { EvaluatedGuidance, ConflictSink } from "../guidance/index.js";
import type { Brand } from "../internal/brand.js";
import { projectHelp, renderCommandReference } from "../internal/help.js";
import { checkReferences, writeReference } from "../internal/references.js";
import { runProduction } from "../internal/runtime.js";
import { retainCli } from "../internal/registry.js";
import { renderReference } from "../internal/invocations.js";
import type { AnyEnvelope, OperationOutcome, ErrorDefinitions, FamilyCode, ExitCode } from "../results.js";
import { decodeWireEnvelope } from "../results.js";
import type { Flag, ParsedFlags } from "../input.js";
import type { Bytes, Milliseconds, NonEmpty } from "../values.js";

export type Environment = Readonly<Record<string, string | undefined>>;
/** Side effects required by the kernel. Transport and logging belong to the application. */
export interface Host {
  readonly files: {
    /** Reject when the file exceeds limit; never return silently truncated input. */
    readonly read: (path: string, limit: Bytes, signal: AbortSignal) => Promise<Uint8Array>;
    /** Same overflow rule as read; cancellation aborts waiting for stdin. */
    readonly readStdin: (limit: Bytes, signal: AbortSignal) => Promise<Uint8Array>;
    /** Resolve existing symlinks, including ancestors of a not-yet-existing file.
     * Directory-only spellings reject existing non-directories; a missing
     * directory result retains a trailing separator. */
    readonly canonicalPath: (path: string) => Promise<string>;
    /** Follows canonical path checks; reference tooling distinguishes missing files. */
    readonly kind: (path: string) => Promise<"file" | "directory" | "missing">;
    /** Publish complete bytes atomically. "reuse-identical-or-refuse" keeps an existing
     * file with identical bytes and refuses different ones; "replace" atomically replaces
     * an existing regular file and refuses a directory (EISDIR) or other entry kind. */
    readonly writeAtomic: (path: string, data: Uint8Array, collision: "reuse-identical-or-refuse" | "replace") => Promise<void>;
    /** Create a directory and missing ancestors; an existing directory succeeds. Refuse
     * an existing file or file ancestor, and never delete, replace or change entries.
     * Check cancellation before and after creation; created directories may remain. */
    readonly ensureDirectory: (path: string, signal: AbortSignal) => Promise<void>;
  };
  readonly now: () => number;
  readonly sleep: (duration: Milliseconds, signal: AbortSignal) => Promise<void>;
  /** The kernel validates the returned hex digest before minting Sha256. */
  readonly sha256: (data: Uint8Array) => Promise<string>;
}

/** Required application state is acquired only after offline routes and parsing finish. */
export type ContextProvider<App, G extends Readonly<Record<string, Flag>> = {}, Code extends string = string> = (input: {
  readonly env: Environment;
  readonly globals: ParsedFlags<G>;
  readonly host: Host;
  readonly signal: AbortSignal;
}) => Promise<
  | { readonly ok: true; readonly app: App; readonly release?: () => void | Promise<void>; readonly error?: never }
  | { readonly ok: false; readonly error: import("../results.js").CliError<Code>; readonly app?: never; readonly release?: never }
>;

/** Optional providers acquire their own read-only context within the total help deadline. */
export type HelpContextProvider = (input: {
  readonly path: string;
  readonly env: Environment;
  readonly signal: AbortSignal;
}) => Promise<readonly { readonly text: string }[]>;
export type HelpContext = {
  readonly load: () => Promise<readonly HelpContextProvider[]>;
  readonly deadline?: Milliseconds;
  readonly maxBytes: Bytes;
  readonly maxBlocks?: 1 | 2 | 3;
};

/** Discriminated acquired state; none has no app and no provider/finalizer. */
export type SelectedContext<Contexts> =
  | { readonly requires: "none"; readonly app?: never }
  | { [K in keyof Contexts & string]: { readonly requires: K; readonly app: Contexts[K] } }[keyof Contexts & string];
/** Original declared file origins, never contents or secret flag paths. '-' denotes stdin.
 * A derived --body-file source uses its logical flag name 'body'. */
export type InputFileSource = {
  readonly kind: "payload" | "argument" | "flag" | "global";
  readonly name: string;
  readonly path: string;
};
export type PostOperationContext<Contexts> = SelectedContext<Contexts> & {
  readonly command: Command;
  readonly outcome: OperationOutcome;
  readonly inputFiles: readonly InputFileSource[];
  readonly env: Environment;
  readonly host: Host;
  readonly signal: AbortSignal;
};
/** Loaded only for execution, while the selected app is still alive; rules run in this process. */
export type GuidanceProvider<Contexts> = (input: PostOperationContext<Contexts>) => Promise<EvaluatedGuidance>;
/** A resolver runs once after the operation while its app is alive; the kernel keeps
 * only a detached snapshot. Filesystem checks and creation of the directory wait until
 * delivery needs an artifact. Routes that never reach this hook use only a static policy. */
export type ArtifactPolicySource<Contexts> = ArtifactPolicy | {
  readonly resolve: (input: PostOperationContext<Contexts>) => ArtifactPolicy | Promise<ArtifactPolicy>;
};
/** Relative skill paths are interpreted inside this consumer-owned root. */
export type DocumentationRoot = { readonly directory: string };

export type ContextProviders<Contexts, D extends ErrorDefinitions, G extends Readonly<Record<string, Flag>>> = {
  readonly [K in keyof Contexts]-?: ContextProvider<Contexts[K], G, FamilyCode<D>>;
};
export type CliOptions<Contexts, D extends ErrorDefinitions, G extends Readonly<Record<string, Flag>>> = {
  readonly name: string;
  /** Nonempty root prose shown after the name in help and references. */
  readonly description?: string;
  readonly version: string;
  readonly family: CommandFamily<Contexts, D, G>;
  readonly commands: readonly Command<CommandSpec, NoInfer<Contexts>, FamilyCode<NoInfer<D>>, NoInfer<G>>[];
  readonly groups?: readonly Group[];
  readonly flows?: readonly Flow[];
  readonly contexts: ContextProviders<NoInfer<Contexts>, NoInfer<D>, NoInfer<G>>;
  readonly guidance?: {
    readonly load: () => Promise<{ readonly default: GuidanceProvider<Contexts> }>;
    readonly conflictSink: ConflictSink;
  };
  readonly output: { readonly maxBytes?: Bytes; readonly artifacts: ArtifactPolicySource<Contexts>;
    /** Told once per run whose response exceeded the output budget at a selection
     * nobody planned to be large. Awaited before the result returns; a sink that
     * throws or rejects is ignored. */
    readonly spillSink?: SpillSink };
  readonly documentation?: DocumentationRoot;
  readonly helpContext?: HelpContext;
  /** Required even without domain connection codes: KERNEL_CONTEXT uses exit 3. */
  readonly doctor: Invocation<"read">;
};
/** A response exceeded the output budget at a selection not planned to be large: no
 * explicit `--out`, no binary export and no selected `artifact-eligible` level. Delivery
 * kept what fits inline and saved the whole response when it could. */
export type SpillEvent = {
  readonly type: "output.spill";
  /** Registered path of the command or validation twin that ran. */
  readonly commandPath: string;
  /** The selected detail level; absent at the default level. */
  readonly level?: string;
  readonly format: "text" | "json";
  /** Attempted complete stdout plus stderr in the requested format, and the budget it exceeded. */
  readonly inlineBytes: Bytes;
  readonly maxBytes: Bytes;
};
export type SpillSink = (event: SpillEvent) => void | Promise<void>;
export type Cli<Contexts = never> = Brand<"Cli", (contexts: Contexts) => void>;

/** Synchronous shape validation only, including reference syntax/root declaration.
 * No filesystem/context acquisition or handler/schema import. Reference tooling
 * validates existence and canonical containment asynchronously before distribution. */
export function createCli<Contexts, const D extends ErrorDefinitions, const G extends Readonly<Record<string, Flag>>>(
  _options: CliOptions<Contexts, D, G>,
): Cli<Contexts> { return retainCli(_options); }

export type RunRequest = {
  readonly argv: readonly string[];
  readonly env: Environment;
  /** Omission resolves nodeHost lazily; injected hosts avoid Node acquisition. */
  readonly host?: Host;
  readonly signal: AbortSignal;
};
export type ResolvedRunRequest = RunRequest & { readonly host: Host };
/** Lazy host factory: importing the runtime never initializes heavy Node builtins. */
export async function nodeHost(): Promise<Host> {
  const { createNodeHost } = await import("../internal/node-host.js");
  return createNodeHost();
}
/** Text is already rendered and byte-bounded across both streams. It is not handler data. */
export type RenderedText = string & Brand<"RenderedText">;
export type RunResult = Brand<"RunResult"> & {
  readonly stdout: RenderedText;
  readonly stderr: RenderedText;
  readonly exitCode: ExitCode;
};
/** Deterministic under an injected host; effects occur through the host/application. */
export function runCli<App>(_cli: Cli<App>, _request: RunRequest): Promise<RunResult> { return runProduction(_cli, _request); }

/** Node adapter owns drain-before-exit and optional compile-cache initialization. */
export async function main<App>(_cli: Cli<App>, _options?: { readonly compileCache?: boolean }): Promise<never> {
  const { runMain } = await import("../internal/process.js");
  return runMain(_cli, _options);
}

/** Registry-derived structured documentation, including generated flags and twins. */
export type HelpFlag = {
  readonly name: string;
  readonly description: string;
  readonly kind: "boolean" | "value";
  readonly source: "domain" | "global" | "file" | "payload" | "selector" | "framework";
  readonly required: boolean;
  readonly repeatable: boolean;
  readonly value: Flag["value"] | { readonly kind: "output-path" };
  readonly fileAlternative?: { readonly name: string; readonly maxBytes: Bytes };
  readonly credentialEnv?: string;
  readonly valuePlaceholder?: string;
  readonly choices?: readonly string[];
  readonly default?: string | number | boolean;
};
export type HelpArgument = {
  readonly name: string; readonly description: string;
  readonly required: boolean; readonly variadic: boolean;
  readonly value: import("../input.js").Argument["value"];
  readonly default?: string | number;
};
export type HelpNode = {
  readonly path: string;
  readonly kind: "root" | "group" | "command" | "validation";
  readonly summary: string;
  readonly description: string;
  readonly usage: readonly string[];
  readonly children: readonly { readonly path: string; readonly summary: string }[];
  readonly related: readonly RelatedCommand[];
  readonly flags: readonly HelpFlag[];
  readonly arguments: readonly HelpArgument[];
  readonly examples: readonly ({ readonly invocation: Invocation; readonly why: string; readonly template?: never }
    | { readonly template: Readonly<Record<string, import("../values.js").JsonValue>>; readonly why: string; readonly invocation?: never })[];
  readonly skills: readonly SkillReference[];
  readonly sections: readonly HelpSection[];
  readonly dynamicHelp: boolean;
  readonly effects?: "read" | "write";
  readonly presentation?: "query" | "outcome";
  readonly levels?: Readonly<Record<string, { readonly selectors: readonly string[]; readonly output: "bounded" | "artifact-eligible" }>>;
  readonly payload?: import("../input.js").PayloadDeclaration & { readonly validatePath?: string };
  readonly output?: "binary" | "artifact-eligible";
  readonly flows: readonly { readonly id: string; readonly steps: readonly { readonly path: string; readonly description: string }[] }[];
};
/** These APIs are offline: they never need a context, host or lazy handler. */
export function helpNode<Contexts>(_cli: Cli<Contexts>, _path: string): HelpNode { return projectHelp(_cli, _path); }
/** Omitted commands document the whole CLI. Listed command or validation leaves bring
 * their generated twins, ancestors and root; roots, groups and unknown paths throw. */
export type ReferenceSelection = { readonly commands?: readonly string[] };
export function commandReference<Contexts>(_cli: Cli<Contexts>, _selection?: ReferenceSelection): string { return renderCommandReference(_cli, _selection); }
export type ReferenceIssue = {
  readonly code: "missing_documentation_root" | "missing_reference" | "outside_documentation_root" | "invalid_reference" | "invalid_payload_example";
  readonly commandPath: string;
  /** A skill path, or payload.examples[<index>] for a payload example. */
  readonly reference: string;
  /** Why the decoder refused an invalid payload example. */
  readonly issues?: readonly import("../results.js").Issue[];
};
export type ReferenceValidation =
  | { readonly ok: true; readonly checked: number; readonly issues: readonly [] }
  | { readonly ok: false; readonly checked: number; readonly issues: NonEmpty<ReferenceIssue> };
export type ReferenceHost = {
  readonly files: Host["files"] & {
    /** Reference-tool-only replacement of an existing document. Absent capability
     * permits check mode only. The kernel artifact writer replaces only a caller-named
     * --out export inside the artifact directory, through Host.files.writeAtomic. */
    readonly replace?: (path: string, data: Uint8Array, signal: AbortSignal) => Promise<void>;
  };
};
export type ReferenceOptions = ReferenceSelection & {
  /** Bounds existing reference-file reads and the written document; defaults to 1 MiB. */
  readonly maxBytes?: Bytes;
  /** Injected host or lazy loader; omission resolves nodeHost only when called. */
  readonly host?: ReferenceHost | (() => Promise<ReferenceHost>);
  readonly signal: AbortSignal;
};
/** Checks actual files and symlink-resolved containment within cli.documentation for the
 * skills of selected nodes, and decodes each selected payload command's examples with its
 * lazy decoder, which loads that handler module (no runner runs, no context is acquired).
 * A selected twin checks its command's skills and examples. A handler module that cannot
 * load rejects; the host is acquired only when there are skills to check. */
export function validateReferences<Contexts>(_cli: Cli<Contexts>, _options: ReferenceOptions): Promise<ReferenceValidation> { return checkReferences(_cli, _options); }
/** UTF-8 sizes after marker replacement: the inserted block with its final newline but
 * without marker lines, the whole candidate document, and the enforced limit. Present in
 * check and write modes after successful reference validation. */
export type ReferenceWriteResult = ReferenceValidation & {
  readonly changed: boolean;
  readonly sizes?: { readonly generatedBytes: Bytes; readonly documentBytes: Bytes; readonly maxBytes: Bytes };
};
/** Build/check entry point validates referenced documents before writing/comparing.
 * check never writes; write replaces only the caller's named generated block. A document
 * over maxBytes is refused with its exact sizes; content is never trimmed to fit.
 */
export function writeCommandReference<Contexts>(_cli: Cli<Contexts>, _options: ReferenceOptions & {
  readonly path: string; readonly marker: string; readonly mode: "write" | "check";
}): Promise<ReferenceWriteResult> { return writeReference(_cli, _options); }

/** Strictly decode untrusted JSON before treating it as a framework response. */
export function decodeEnvelope(value: unknown): AnyEnvelope { return decodeWireEnvelope(value); }
export function renderInvocation(invocation: Invocation, executable: string): import("../values.js").ShellSafe { return renderReference(invocation, executable); }
