# Public contract

This document describes the shared CLI behavior and TypeScript package API.
See the [native interface](../../ocaml/lib/cli_for_agents.mli) for OCaml
declarations. The design proposal in this directory preserves historical context.

Read [adding a command](../implementation/add-a-command.md) for concise examples
of plain/payload reads and writes, contexts, renderers and guidance. Source
signatures are canonical; deep source/dist imports are not supported.

## Public boundary

The package has four export paths, 44 function exports and two constant objects.
The [complete value/type/owner inventory](../implementation/api-inventory.md)
is reconciled with built ESM. Private brands appear in declarations for checking,
but their key and stamping mechanisms have no public export.

| Import | Implemented values |
| --- | --- |
| `cli-for-agents` | `commandsFor`, `matching`, `defineGroup`, `defineFlow`, `invocation`, `validationInvocation`, `runner`, `writeRunner`, `payloadRead`, `mutation`, `defineErrors`, `recoveryFacts`, `page`, `fitPage`, `printedTextBytes`, `isReservedLabelLine`, `elide`, `binaryArtifact`, `bytes`, `count`, `milliseconds`, `id`; constants `kernelErrors`, `protocolLimits` |
| `cli-for-agents/runtime` | `createCli`, `runCli`, `main`, `nodeHost`, `helpNode`, `commandReference`, `validateReferences`, `writeCommandReference`, `decodeEnvelope`, `renderInvocation` |
| `cli-for-agents/guidance` | `hint`, `instruction`, `defineReminderRule`, `defineSteering`, `evaluateGuidance` |
| `cli-for-agents/testing` | `createTestHost`, `runForTest`, `contractTests`, `createContractFixtures`, `expectBounded`, `expectLazy`, `expectDisclosureParity` |

`family.defineCommand(spec, binding)` and `catalog.error(code, options)` are
callable members. No public parser, arbiter, artifact writer or unbounded renderer
seam is exposed. `examples/notebook` remains an intentionally compile-only fixture; the
local/remote pilots are the runnable examples.

## Declaration and input derivation

`commandsFor<Contexts>()({ errors, globalFlags })` binds the literal context map,
error catalog and globals once. Each command selects one `requires` key; `none`
skips acquisition and removes `app` from its handler input. `createCli` accepts
that family, member commands, groups, contexts, output policy and a runnable read
`doctor` invocation. Synchronous construction checks graph/reference shapes and
membership without importing handlers, acquiring app state or checking files.
Every context key requires a provider, including optional properties in the
context map; a provider may still return an optional app value when declared.

Keep specs literal, for example `as const satisfies CommandSpec`. The binding
contains nonempty examples and a lazy handler module loader. Widened/open input
inventories, unknown caller keys and secret suggestion values fail compiler
controls. Runtime admission checks JavaScript/erased values, duplicate paths,
parents, examples, catalog membership and name collisions within each complete
leaf input model. Different leaves may use the same flag name with different
kinds or generated/domain roles. Globals and framework help/JSON/version flags
may surround command-path tokens; command-specific flags follow the full leaf path.

Caller inputs and handler inputs are distinct:

- Flags are optional unless required; arguments are required unless optional or
  defaulted. Defaults may be omitted by callers and are present for handlers.
- Finite enums, URLs, integer ranges, string bounds/patterns and optional domain IDs
  are supported. Repeatable flags and final variadic positionals produce arrays.
  Required variadics need an item. Passthrough after `--` is explicitly declared.
- File-valued inputs accept paths or `-` stdin and resolve to UTF-8 text. A string
  flag can declare a bounded, exclusive `--name-file` alternative. Structured
  payload `--file` is a separate declaration. Multiple selected stdin consumers
  fail before reading; invalid input fails before application acquisition.
- A payload declaration carries nonempty `examples: [{ payload, why }]`, the file
  contents help prints as `Example: <compact JSON> — <why>` on the command and its
  twin. Each example fits the payload's `maxBytes`, and a command's examples together
  fit `protocolLimits.payloadExamples` (4,096 serialized bytes) so help stays inline.
  An optional `schema: Invocation<"read">` names a read command of the same CLI that
  prints the full schema document; help prints it as `Schema: <tool> <command>`, and
  registration checks that it is a member read that parses as written. The schema is
  an ordinary command, so it keeps lazy loading, bounded delivery and spill.
- A payload can declare `textInput: { flag: "prompt", field: "brief", description }`.
  The same input model derives `--prompt` and `--prompt-file`. A caller supplies
  `--file`, or one of the two text forms, or `--file` together with one of them,
  including on validation twins; the two text forms exclude each other. Text is
  preserved literally and wrapped as `{ brief: text }` before the existing schema
  decoder. With `--file`, the text becomes field `brief` of the file's JSON object:
  a file that is not an object, or that already holds that field, is refused, as is
  a combined payload over `maxBytes`. This is how a caller keeps a long document
  out of a JSON string: the file carries the settings and the text file the
  document. `maxBytes` bounds raw UTF-8 text (the JSON wrapper can be larger). Text
  and combined writes hash the UTF-8 bytes of the `JSON.stringify` of the decoded
  object; JSON file writes alone retain their original byte hash. Commands without
  this declaration still require `--file`. Caller examples and invocations use
  `{ flags: { prompt: text } }`, `{ flags: { "prompt-file": path } }`,
  `{ file: path }`, or `{ file: path, flags: { "prompt-file": path } }`; handler
  flags do not include these generated payload inputs.
- Level keys derive selectors. Explicit nonempty tuples support combinations such
  as `--context --full`. Selection requires a unique most-specific declared set;
  ties, incomparable matches and extra selector tokens fail. Domain filters remain
  independent.
- All reads, exports and payload writes declare `--out`. Reads and generated
  checks accept `--json --out <path>` at any level. Text exports require
  `output: "artifact-eligible"` on the command or selected level. Binary
  commands always export. A bounded payload write refuses a destination and
  names its check. A check never inherits its write's export. Offline help and version responses refuse destinations too.
- `invocation` checks exact caller inputs and preserves argument token boundaries.
  Secret flags are excluded; only a declared credential environment fallback makes
  omission runnable. `validationInvocation` targets the generated read-only twin.
  Runtime rebinding checks the current CLI's registry and accepted inputs.
  References must retain nonsecret scope/filter/cursor values supplied by the
  application. An invocation is plain JSON with no hidden identity: hints, error
  continuations and received references are all rebound by path against the
  current CLI before use.

The same `inputModel` supplies parser, help and invocation acceptance. `defineFlow`
is help/reference sequence metadata; lazy steering constructs actual next steps.

### Shared input rules

TypeScript and OCaml use the same rules for declared values, payloads and file
inputs. The [input cases](../../ocaml/test/input-interop.mjs) exercise both CLIs.

* **Patterns.** A pattern searches anywhere in the token with ECMAScript Unicode
  semantics. Use `^` at the start and `$` at the end to require a whole token.
  Patterns use printable ASCII literals, escaped regular-expression punctuation,
  `.`, character classes such as `[a-z0-9-]` or `[^A-Z]`, and the escapes
  `\d`, `\w`, `\s`, `\D`, `\W`, `\S`. Each atom can have one greedy quantifier
  (`?`, `*`, `+`, `{n}`, `{n,}` or `{n,m}`) with decimal counts from 1 through
  255 and no leading zeros. Classes take literal characters and ranges, with
  no escapes or nested brackets. Both libraries reject unsupported syntax
  at declaration. For other rules use `matching(pattern, description, accepts)`
  or `Input.matching ~pattern ~description accepts`. The predicate decides
  acceptance and help prints the supplied pattern. Pass that value directly
  to the flag or argument to preserve the predicate.
* **URLs.** Require a scheme matching `[A-Za-z][A-Za-z0-9+.-]*` and a colon.
  Reject controls and ECMAScript whitespace anywhere. HTTP, HTTPS, FTP, WS and
  WSS require `//` followed by a nonempty authority. Scheme matching ignores
  case. For any scheme, a nonempty authority ends before the first `/`, `?`
  or `#`. After any credentials ending at the last `@`, it needs a nonempty
  host or a bracketed IPv6 address. Plain hosts exclude `:`, `[`, `]`, `\`,
  `<`, `>`, `{`, `}`, `^` and `|`. A port after a colon is empty or decimal
  from 0 through 65535. The handler receives the original spelling.
* **Files.** String flag alternatives preserve literal UTF-8 including an
  initial BOM, empty text and NUL. Declared byte and UTF-16 length bounds
  still apply. Structured JSON rejects duplicate keys within each object,
  including names that decode to the same string after unescaping. Keys and
  string values reject unpaired surrogate escapes so that every decoder can
  receive valid UTF-8.
* **Payload hashes.** A file alone keeps its original bytes. With text alone
  or alongside a file, hash the UTF-8 bytes of `JSON.stringify(payload)`
  before schema decoding, with JavaScript object-key enumeration order and
  number spelling. Set `combinedWhy` or `~combined_why` for a schema refusal
  specific to combining a payload file with a text input. The schema issues
  and their paths are preserved.

## Execution and context lifetime

| Behavior | Lazy module contract |
| --- | --- |
| Plain read | `ReadHandler` with default `run` plus exactly the declared level runners |
| Scalar write | `WriteHandler.run`, returning `CommitReport<Data, Code>` |
| Payload read | `payloadRead({ decode, run, levels? })`; no validation twin |
| Payload write | `mutation({ decode, prepare, commit })`; twin shares decode/prepare |

Payload modules carry a structural Standard Schema v1 decoder that matches the
official v1 types, including explicit `undefined` optional members, so Zod and other
conforming libraries assign directly under `exactOptionalPropertyTypes`. Schema
libraries are app-owned and lazy. File, JSON and schema errors occur before context
acquisition.

A successful preparation returns an opaque `value` and may add a JSON-safe
`preview` (any JSON value, typed by `Preparation`'s trailing `Preview` parameter)
and one hint or instruction. An optional `text` supplies the check's primary
text in place of structural output. The kernel never serializes or freezes
the opaque value. The validation twin returns
`{ valid: true, payloadHash, preview? }` with that guidance and never commits. Its
outcome is `{ state: "valid" }` unless the preparation supplies one, so the final
line of every passing check is its verdict. The
write prepares again, ignores successful-preparation guidance, text and preview, passes
only `{ value, payloadHash }` to commit, and returns commit's own result and
guidance. A refusal's guidance applies to check and write alike. A check is not an
approval: preparation purity and durable domain truth remain application obligations.

A context provider receives typed globals, environment, host and cancellation,
and returns app state plus optional release, or a catalog error. Execution calls
the post-operation hook while the app is alive: it collects guidance and captures a
detached artifact policy snapshot (a static policy, or the resolver's result), then
releases exactly once. Capturing does no filesystem work; a resolver failure is kept
as a deferred policy failure. Release/hook failures cannot erase a known operation
result. The post-operation context's `guided` flag records whether the handler
already supplied a hint or instruction. Rendering and delivery occur afterward.

`runner` and `writeRunner` retain each DTO/text pairing privately. Renderers are
synchronous primary-text functions; reserved protocol prefixes and controls are
rejected. The default structural text is `JSON.stringify(data, null, 2)` in
JavaScript key order. Use `Ecma.structural` in OCaml. Actual text/JSON
disclosure parity needs consumer tests.

## Results, effects and guidance

Author `Result<Data>`, `CommitReport<Data>` and other DTO-bearing types with
explicit data parameters. Ordinary interfaces work without index signatures.
Framework `Any*` slots anchor `JsonValue` directly; they do not recursively default
`JsonData<JsonValue>`. JSON boundaries reject cycles, nonfinite numbers, undefined,
functions, sparse arrays and non-plain objects, and keep a detached frozen copy.
Binary requests are distinct from JSON.

`OperationEffect` owns `read`, `not_applied`, `applied` and `unknown`. Success
permits read/applied only. Applied writes carry bounded `recoveryFacts` containing
app-reported IDs. An unacknowledged write gets unknown recovery identifying its
registered command and, for payload writes, its hash; no durable ID is invented.
Inspect doctor/continuation and saved state before repeating a mutation.

An error caught from a handler, a runner check, a context provider or a handler module
that cannot load carries `error.details.thrown: { name, message?, cause? }`: the
error's class, its message
on one line cut to 512 serialized bytes, and the same for its direct cause (Node's
`fetch` puts the network error there); never a stack. The invocation's secret flag
values, including resolved credentials and their trimmed forms, are replaced by
`<redacted>`; other text in
an application's exception message is printed, so do not put secrets in exception
messages. Cancellation carries no cause, and secondary guidance, policy and release
failures still never echo exception text. A public constructor that refuses its
caller's value (`recoveryFacts`, `page`, `fitPage`, `elide`, `binaryArtifact`, `matching`, `bytes`, `count`,
`milliseconds`, `id`, `invocation`, `validationInvocation`, a catalog's `error`, `hint`,
`instruction`) throws a `TypeError` whose `name` is `ContractError`; one that
escapes a handler is `KERNEL_CONTRACT` instead of `KERNEL_HANDLER`. Either way the
effect stays as observed: once a write runner has started it is `unknown`, because
only the application knows whether it dispatched, and a handler that knows it did not
returns `not_applied`. Build recovery references before dispatching a write.

`defineErrors` owns code/class/default refusal rationale. Connection failures
centrally receive the registered read doctor; a continuation supplements it.
Exits are 0 success, 1 failure, 2 usage/local input, 3 connection/authentication and
4 version mismatch. A local input refusal names its stage in `message` (read,
byte limit, UTF-8, JSON, file value or thrown decoder) and, in `why`, the flag, argument or
payload, its quoted path or stdin, and the cause, including the JSON parser's line and
column when available, and for a file value the declared bound and the text's measured
length. Long paths are elided, secret paths are omitted, and file contents
and exception text are never echoed; returned schema issues keep their paths in `issues`.
Text omits the `why:` line when it exactly equals the message; JSON keeps
`error.why` on every error. Later rendering/guidance/delivery failures preserve an existing
domain classification and appear as secondary kernel failures. An otherwise
successful operation with a conflict/output failure becomes exit 1 and retains
known effect/recovery. `why` and failure issues occur only inside `error`;
success diagnostics occur only in top-level `issues`.

### Presentation and outcomes

Read commands default to `presentation: 'query'`; read-only checks and job status
commands declare `presentation: 'outcome'`. Writes and generated validation twins
always use outcome presentation. Help discloses the effective presentation.

A result or preparation may supply `outcome: { state, id?, reason? }`, at most 256
serialized UTF-8 bytes for the whole object. It describes the reached domain state,
independently of `ok` and `effect`: saving a request can succeed with `effect:
'applied'` and `state: 'pending_approval'`. Include the actual identifier and reason
when relevant. Immediate obligations still belong in `instruction`, not `reason`
or `hint`. Preparation outcomes appear on the validation twin (or on refusal);
commit reports supply the write's actual outcome.

Text queries lead with an authored outcome digest when present, then primary text,
issues, reminders and hint. Other successful commands put primary text and issues
first, followed by reminders, hint, and one `outcome:` line. Failures keep their
actionable `error:` line first and also end with an outcome. The final outcome names
success/failure, the failure exit class/code, effect, recovery identifiers (each
reported reference as `<kind> <id>`, or an unknown acknowledgment's command and advice),
and any authored domain state. `instruction:` is always last when present. A generic
success/failure outcome is derived from existing envelope facts when the handler
does not supply domain state; no domain identifier is invented. JSON carries the
same facts in `ok`, `error`, `effect`, `recovery`, and optional `outcome`.

Outcome state survives response spilling, explicit output, and delivery failures.
Custom primary renderers cannot spoof the reserved `outcome:` label. Update tests
that expected standalone `effect:`/`recovery:` lines before the body; these facts now
appear together in the final outcome line.

Handlers author one hint or instruction. Rules evaluate pure synchronous
predicates in the CLI process, returning candidates, provenance and firing events.
They do not arbitrate handler guidance. Sources with rules require a firing sink;
configured local arbitration requires a conflict sink. Evidence is optional.

A `GuidanceProvider` returns the one batch evaluated for the executing command.
A malformed or wrong-command batch is a contract failure; the runtime never
synthesizes firing evidence.

After a successful validation twin the kernel generates one fallback hint,
`Apply the validated payload: <tool> <write> ...`, when the original invocation
replays faithfully: arguments up to the first omitted positional, globals, repeated
and boolean flags, inline payload text, the payload file and file origins (`--name-file` paths, never
file contents). Rebinding and reparsing must reproduce the same parsed inputs. It is
omitted, without failing the check, for consumed stdin, a supplied secret, nonempty
passthrough or a reference over its byte limit; environment credential fallbacks
stay implicit. It is advice, not authority to write.

Response assembly is the sole arbiter. A handler or preparation hint wins, then the
deterministic rule hint, then the generated fallback. Instructions suppress hints. Reminders
are priority ordered, tied by stable rule ID, text-deduplicated and capped at two.
Distinct required instructions produce one stop-and-report conflict retaining
provenance. Sink failures remain diagnostics without removing required guidance.

## Bounded delivery and process output

Every `runCli` path ends in artifact delivery. The default combined stdout/stderr
budget is 32,768 **serialized UTF-8 bytes**, including line feeds. Budgets below
8,192 fail before execution. The command's `maxBytes` replaces the CLI budget for
its replies, including its validation twin. Help and parse refusals use the CLI
budget.

The following limits apply to serialized JSON. Each active reminder must fit
alone before any rule fires. Assembly checks the selected reminders together.

| Mandatory field group | Maximum bytes |
| --- | ---: |
| Instruction | 1,024 |
| Selected reminders combined | 1,024 |
| Compact recovery | 1,024 |
| Doctor/continuation references combined | 1,024 |
| Artifact manifest | 2,048 |
| Domain outcome | 256 |

A successful automatic spill preserves the exit code, effect, recovery, required
guidance and original classification. The payload carries
`spill: { format, inlineBytes, maxBytes }` exactly when the manifest reason is
`stdout_budget_exceeded`. The attempted reply in the requested format costs
`inlineBytes`. The manifest's `bytes` measures the saved file, which can differ.
Explicit exports and binary receipts carry no spill metadata.

Text delivery keeps the beginning of a query or the end of an outcome. It
prefers whole lines, cutting a single line at a Unicode character boundary only
if no whole line fits. A `notice: partial output:` line brackets the excerpt
and reports the omitted bytes and whether the full response was saved. If
nothing fits, the notice appears once. Successful explicit exports, binary
receipts and selected artifact-eligible levels skip the excerpt. A selected
level's spill prints the attempted size and budget before the artifact line.

Text failures lead with the error and any references. By default their body
fits four lines and 2,048 bytes, counting primary text, blank lines, issues,
details and each LF. The command's `failureDetail` replaces both limits with
one byte allowance, including zero. Up to four original secondary failures fit
separately. Exceeding either allowance triggers compact delivery even within
the output budget, with `diagnostics_exceeded` for an automatic save. The saved
artifact holds the whole JSON envelope. The inline reply keeps the beginning
of the failure body even for an explicit export. JSON replies use only the
output budget.

Delivery attempts at most one publication. While fitting a receipt, it first
tries to retain the hint and issues, then drops the hint before reducing
diagnostics. It tries restoring the hint after that reduction. Secondary
failures can collapse to one entry per code. Under further pressure it can
replace the primary message, retaining the classification and rationale.
For each choice, text tries shell references then structured argv. A final
fallback prints compact JSON on the usual text channel. An automatic overflow
without an available policy discloses the omission without an extra failure.
If publication fails, an existing error stays primary.

Supply `onSpill` to `runCli` or `main` to observe unplanned command overflows,
including failed saves. After finalizing the reply the kernel reports
`{ commandPath, level?, format, inlineBytes, maxBytes }` once, before writing
the streams. Callback failures leave delivery unchanged. An artifact-eligible
level plans its output, as does an artifact-eligible command with no selected
level. A validation twin reports its own path and always treats overflow as
unplanned. Binary replies, explicit exports, offline answers and overflows
confined to the diagnostic limits skip the callback.

Artifact policy is explicit or resolved from environment/app state before release.
Delivery prepares it only when a response needs an artifact: it canonicalizes the
directory and forbidden roots through symlinks, refuses a directory inside a
forbidden root before creating anything, then creates the missing configured
directory and ancestors through `Host.files.ensureDirectory`. A small inline response
does no artifact filesystem work and succeeds even when the policy is missing,
forbidden or unavailable. Caller-selected nested `--out` parents must already exist.
Policy failures report fixed causes (invalid policy, forbidden root, file in place of
the directory, unresolved path, denied permission, no space, non-directory ancestor,
generic creation failure) with the configured directory when it fits; resolver and
host exception text is never printed. Routes that never reach the post-operation
hook use only a static policy and never call a resolver.

An explicit `--out` atomically replaces a regular file, including through a
symlink, with a private file (mode 0600). Its resolved path must be strictly
inside the artifact directory and outside every forbidden root. A resolved name
beginning with 64 lowercase hexadecimal digits followed by a hyphen is reserved
for automatic artifacts. Spills and binary exports without `--out` reuse identical
bytes at their content-addressed path and refuse collisions.
Manifests report absolute path, actual
bytes/SHA256, format/media type, reason and `contains`.
JavaScript strings in reply data can contain isolated UTF-16 units. These
travel as JSON escapes. OCaml's `decode_envelope` restores the internal
representation used by `Ecma.encode`. Raw wire bytes must be valid UTF-8.
Wire decoding enforces the writer's media-type syntax and format/content
correlation: binary format requires binary contents, and other formats cannot
claim binary contents. Decoding does not grant filesystem authority.

`fitPage({ items, total, more, reveal, detail, respond, budget })` returns the longest
fitting prefix as a page. `respond(page)` supplies the whole command result as
`{ data, text? }`, including headers, related handles and the continuation for that
cut. Both compact JSON of `data` and its printed primary text must fit the budget
(default 32,768 bytes) less `protocolLimits.pageReserve` (4,096 bytes for the
envelope, guidance and outcome). Text defaults to indented JSON of `data`. Commands
that return the page directly can pass `text(page)` or use the default renderer.
OCaml's `fit_page` takes a `respond` that builds the reply `data` itself.

Renderers must be deterministic. With the continuation omitted, adding rows must
never decrease the measured size. Adding a continuation can increase it by a
different amount at each cut. A row too large to fit alone becomes a `PageElision`
with its serialized `bytes`, its `detail(row)` read (up to 1,024 serialized bytes)
and its zero-based `sourceIndex` in the supplied items. An empty input returns a
terminal page. With `respond`, fitting throws if the fixed response data or text
prevents even that empty page or the first elided row with its continuation from
fitting. The page-only form retains its one-row fallback.

`isReservedLabelLine(line)` tests whether a physical line starts with a
delivery-owned label, ignoring case and leading whitespace. Delivery prefixes such
lines with `| `, and leaves blank lines before them alone. `printedTextBytes(text)`
measures a complete primary text block using the same validation, trailing
whitespace trimming and quoting as delivery. Its UTF-8 count includes the final
newline of a nonempty body. Protocol lines have their own cost.

`elide(value, { maxBytes, reveal })` returns a detached frozen copy of a value whose
serialized JSON fits `maxBytes`, or `{ elided: true, bytes, reveal }` with the measured
size and a read invocation that returns the value, the per-field counterpart of a
truncated page's `Omission`. Levels bound a whole command; `elide` names the one read
that returns one large field. A text renderer prints the reveal itself, for example
with `renderInvocation` and the CLI's own name.

`binaryArtifact` snapshots finite `Uint8Array` bytes and carries separate JSON
summary/media type/basename. It always uses the artifact writer. No streaming source
or direct byte stdout path exists.

The manifest identifies the representation saved for each request.

| Request | Automatic spill | Explicit `--out` |
| --- | --- | --- |
| `--json` | the complete envelope (`format: "json"`, `contains: "response"`) | command data when present, otherwise the complete envelope |
| text, success | the complete text output that did not fit (`format: "text"`, `text/plain`, `contains: "response"`) | the command's text rendering only (`contains: "data"`) |
| text, failure | the complete envelope as JSON | the complete envelope as JSON |

Use the saved envelope to inspect structured diagnostics without rerunning a mutation.

Text success goes to stdout and text failure goes to stderr. JSON is one envelope on
stdout. `main` owns SIGINT/SIGTERM cancellation, stream writes, callback/drain
settlement, quiet EPIPE handling and process exit. Other output failures do not
retry the operation or write a replacement envelope. Compile cache is opt-in and
feature-detected. The optional `main` argument `argv` excludes the executable.
`runCli` accepts an injected host or lazily resolves `nodeHost`.
A structural `Host` implements `files.ensureDirectory(path, signal)`: it creates the
directory and missing ancestors, succeeds for an existing directory, refuses a file
or file ancestor without changing it, and checks cancellation before and after.

## Help, testing and enforcement limits

Help/version/exit-codes and parse refusals import no handler or application
transport and acquire no app. Optional help enrichment requires declaration opt-in,
uses one total deadline (default 500 ms), at most three bounded blocks and a silent
byte-identical static fallback. Dynamic providers must cooperate with cancellation.
`helpNode` and `commandReference` are offline. A route token that is not a valid
command name, such as one argv token holding `ticket start`, is an unknown command
path like any other: the refusal names the hub's help and lists its commands.
Optional `CliOptions.description`
is the root help/reference prose; text prints the summary once and omits a description
that is empty or equal to it. `commandReference(cli, { commands })` documents the
selected command or validation leaves, a selected write's generated twin, their
ancestors and the root, with child navigation filtered to documented nodes; related
links may point outside the selection. Roots, groups and unknown paths throw.
Asynchronous `validateReferences` and `writeCommandReference` accept the same
selection, check actual files and canonical containment for included nodes' skills,
and decode each included payload command's examples through its lazy decoder: that
loads the payload handler module but runs no runner, acquires no context and needs no
host. A refused example is an `invalid_payload_example` issue whose `reference` is
`payload.examples[<index>]` and whose `issues` are the decoder's; a handler module
that cannot load rejects the call. Named-block check mode does not write. The writer reports UTF-8 `sizes`
(generated block, whole document, limit) after successful validation and refuses a
document over `maxBytes` with those counts instead of trimming.

The testkit runs the production runtime, captures output/artifacts/host calls/events,
and supplies eight inherited cases. `runForTest` renders the requested format
without rewriting argv; one valid explicit `--json[=bool]` that contradicts it
throws before host or handler access, while malformed or duplicate format flags stay
testable usage failures. `createTestHost({ directories })` seeds empty virtual
directories. Default fixtures are canonical library controls; consumers supply all
eight callbacks to prove their own services. The eighth, `default-level-inline`,
requires one worst-case default run for each query whose spec omits `output`, or
an `unverified` entry for that query. A spec declaring `binary` or
`artifact-eligible` is exempt, and listing it under `unverified` is a stale entry.
Each run is measured against its command's own budget. `expectDisclosureParity` checks
caller-supplied field inventories, not the meaning of prose, with an explicit typed
JSON-only exception inventory (reason, extra fields, deletion condition); exceptions
never relax byte bounds. A failure lists every mismatched command in path order with
its text-only, unlisted JSON-only and stale exception fields.

Types and architecture tests are guardrails, not a callback sandbox. Applications
own schema semantics, storage transactions, preparation purity, transport security,
durable logging and truthful reported IDs. Test-host clocks and
files are deterministic substitutes; actual host/process/pilot tests provide the
real filesystem/transport evidence. Supported runtime evidence is enumerated in
the final report, not a claim for every operating system.

Owner-controlled consumers use private local snapshots built fresh by `prepack`.
Consumer migrations/wire cutover, registry publication, Commander replacement,
plugin synchronization, optional transport/job/gate/identity/digest kits, live
progress, streaming artifacts, raw-output escape hatches, interactive prompts and
ANSI/TTY branches are outside this milestone.
