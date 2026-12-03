# Canonical API and runtime ownership inventory

Ownership map for the 43 functions and two constant objects across the four package
surfaces. All listed functions have implemented owners; no public path reaches the
unused private scaffold helper. No deep import below the four package export paths is
a supported consumer API. Source signatures are canonical, not copies in this
document; reconcile this map against `src` when a public signature changes.

## Public value exports

| Package surface | Export | Runtime owner | Contract / production caller |
| --- | --- | --- | --- |
| root | bytes | kernel-values | Validated finite byte unit; all bounded IO/delivery |
| root | count | kernel-values | Validated count; disclosure |
| root | milliseconds | kernel-values | Validated duration; host/help |
| root | id | kernel-values | Validated domain-branded identifier; parser/consumers |
| root | defineErrors | kernel-values | Finite catalog, reserved codes, default rationale; command families |
| root | kernelErrors | kernel-values | Sole finite kernel code/class/rationale inventory; every runtime owner |
| root | protocolLimits | kernel-values | Canonical UTF-8 serialized field/output limits, including a command's payload examples together; ingress and delivery |
| root | recoveryFacts | kernel-values | Bounded app-reported IDs; write handlers/execution |
| root | commandsFor | registry-parser | Binds context map/catalog/globals; consumers |
| root | defineGroup | registry-parser | Static group/help declaration; consumers |
| root | defineFlow | registry-parser | Reference-sequence metadata; consumers |
| root | invocation | registry-parser | Exact, credential-safe registered command reference; guidance/paging |
| root | validationInvocation | registry-parser | Payload-write twin reference, same caller inputs; consumers |
| root | mutation | execution-lifecycle | Checked lazy schema/prepare/commit module; payload writes |
| root | payloadRead | execution-lifecycle | Checked lazy schema/read/level module; payload reads |
| root | runner | execution-lifecycle | Retains checked Data/text pairing privately; response consumes renderer |
| root | writeRunner | execution-lifecycle | Commit-result Data/text pairing; response consumes renderer |
| root | page | page-disclosure | Already-paged source and typed read continuation; handlers |
| root | fitPage | page-disclosure | Fits complete response data and printed text around a candidate page, with its actual continuation and the envelope reserve. PageElision identifies a withheld row by sourceIndex and detail read |
| root | printedTextBytes | page-disclosure | UTF-8 bytes contributed by printed primary text, including its terminating newline when nonempty |
| root | isReservedLabelLine | kernel-values | Checks the delivery-owned label prefix on one physical line |
| root | elide | page-disclosure | One value kept, or withheld behind its measured serialized size and a typed read that returns it; handlers |
| root | binaryArtifact | artifact-delivery | Finite bytes/media type/basename/JSON summary request; handlers |
| runtime | createCli | runtime-composition | Synchronous graph/shape construction via registry; consumers |
| runtime | runCli | runtime-composition | Resolve/execute/hook/finalize/arbitrate/assemble/deliver; process adapter/testkit |
| runtime | nodeHost | node-host | Lazy bounded Node capabilities; runCli and reference tooling |
| runtime | main | process-adapter | Drain streams, EPIPE, exit, optional compile cache; executables |
| runtime | helpNode | help-reference | Structured static registry projection; runtime offline route |
| runtime | commandReference | help-reference | Offline marker-block content for the whole CLI or a `{ commands }` selection with twins/ancestors; reference tooling |
| runtime | validateReferences | help-reference | Async file existence/canonical containment for selected nodes' skills via lazy/injected host, and decoding of selected payload commands' examples through their lazy decoders (loads those handler modules; runs no runner, acquires no context); build/check tooling |
| runtime | writeCommandReference | help-reference | Validates references then write/check named block, reporting UTF-8 block/document sizes; consumer tooling |
| runtime | decodeEnvelope | response-assembly | Validates untrusted envelope and bounded protocol; testkit/transport consumers |
| runtime | renderInvocation | registry-parser | Safe token rendering; response/help |
| guidance | hint | kernel-values | Bounded action and invocation constructor; handlers/rules |
| guidance | instruction | kernel-values | Bounded required protocol with owner ID; handlers/rules |
| guidance | defineReminderRule | guidance-candidates | Checked reminder declaration; state authority |
| guidance | defineSteering | guidance-candidates | Checked hint/instruction rule; state authority |
| guidance | evaluateGuidance | guidance-candidates | Candidates/provenance/firings only; rules run in the CLI process |
| testing | createTestHost | node-host | Implements file/directory fixtures, snapshots, directory creation, call recording and deterministic clock/sleep cancellation; consumer-testkit and contract tests consume it |
| testing | runForTest | consumer-testkit | Concrete keyed contexts plus the production runtime rendered in the requested format; explicit contradictory format flags throw; consumers/pilots |
| testing | contractTests | consumer-testkit | Runner-neutral contract case inventory; consumers |
| testing | expectBounded | consumer-testkit | Checks final serialized stream budget; consumer cases |
| testing | createContractFixtures | consumer-testkit | Eight fixture callbacks: seven canonical library controls and empty `default-level-inline` evidence that reports every unproven bounded query default; consumers replace all callbacks to prove their domain paths |
| testing | expectDisclosureParity | consumer-testkit | Caller-supplied projection inventories plus typed disclosure exceptions; one failure lists every mismatched command's field differences; final byte bound always applies |
| testing | expectLazy | consumer-testkit | Declaration/help import laziness; consumer cases |

The family method `defineCommand(spec,binding)` belongs to registry-parser;
`ErrorCatalog.error(code,options)` belongs to kernel-values. They are callable
members, not additional package-level exports. No public parser, arbiter, execute,
policy resolver or artifact writer exists.

## Public type owners

| Source / exported type family | Canonical types | Owning runtime context |
| --- | --- | --- |
| values | ArtifactPath, Bytes, Count, Id, JsonData, JsonValue, Milliseconds, NonEmpty, Sha256, ShellSafe | kernel-values |
| input | Argument, CallerInputs, ParsedInputs, ParsedFlags, ExampleInputs, Flag, InputSpec, Inputs, PayloadDeclaration, PayloadExample, MutationPayloadDeclaration, StandardSchema, ValueKind | registry-parser (declarations/parsing); execution-lifecycle (lazy schema) |
| commands | Command, CommandBuilder, CommandFamily, CommandExample, CommandSpec, DisclosureLevel, Flow, Group, HelpSection, Invocation, RelatedCommand, SkillReference | registry-parser; help-reference consumes the same metadata |
| runners | HandlerContext, HandlerInput, HandlerModule, MutationHandler, MutationModule, ReadHandler, WriteHandler, PayloadHandlerInput, PayloadReadHandler, PayloadReadModule | execution-lifecycle |
| results | AnyCommitReport, AnyEnvelope, AnyFailure, AnyResult, AnySuccess, CliError, CommitReport, Effect, Envelope, ErrorCatalog, ErrorDefinitions, FamilyCode, KernelCode, ErrorOptions, ExitClass, ExitCode, Failure, Issue, OperationEffect, SuccessfulEffect, WriteEffect, OperationOutcome, CompactRecovery, ReportedRecovery, UnknownAcknowledgment, RecoveryReference, ResponseError, SecondaryFailure, Preparation, Prepared, Result, Success | kernel-values owns constructors/catalog/recovery; execution-lifecycle owns preparation/provenance; response-assembly owns envelopes/classification |
| disclosure | AnyPayload, AnyBinaryArtifactRequest, BinaryArtifactRequest, ArtifactManifest, ArtifactPolicy, Elision, ResolvedArtifactPolicy, Omission, Page, PageElision, Payload, Total | page-disclosure (page/omission/elision); artifact-delivery (policy/request/manifest); response-assembly (payload) |
| runtime host/context | Environment, Host, ContextProvider, ContextProviders, SelectedContext, InputFileSource, PostOperationContext, GuidanceProvider, ArtifactPolicySource, CliOptions, SpillEvent, SpillSink, Cli, RunRequest, ResolvedRunRequest, RenderedText, RunResult | node-host (capabilities); execution-lifecycle (acquisition/lifetime and immutable nonsecret file origins); runtime-composition (wiring); artifact-delivery (bounded RenderedText/RunResult) |
| runtime help/reference | HelpContextProvider, HelpContext, DocumentationRoot, HelpFlag, HelpArgument, HelpNode, ReferenceIssue, ReferenceValidation, ReferenceHost, ReferenceOptions, ReferenceSelection, ReferenceWriteResult | help-reference |
| guidance | Hint, Instruction, RuleId, Reminder, ReminderList, HandlerGuidance, FinalGuidance, WireGuidance, ReminderRuleDefinition, ReminderRule, SteeringDefinition, SteeringRule, GuidanceRule, ConflictingInstruction, GuidanceConflict, GuidanceEvent, GuidanceEventSink, RuleRegistration, RuleFiring, ConflictEvent, FiringSink, ConflictSink, GuidanceProvenance, GuidanceCandidate, EvaluatedGuidance, GuidanceEvaluation | guidance-candidates owns rules/evaluation; response-assembly owns final selection; kernel-values owns bounded hint/instruction constructors |
| testing host | HostCall, TestHost | node-host owns implemented file/clock/sleep capabilities and recording; consumer-testkit consumes them |
| testing cases | ContractCase, TestRunResult, TestRunOptions, TestEvent, ContractCaseName, ContractEvidence, ContractFixtures, JsonTestRun, DisclosureException, DisclosureParity | consumer-testkit |

Any* types anchor JsonValue directly. Author DTO types have explicit Data/Summary
parameters. Do not add recursive JsonData<JsonValue> defaults or suppress isolated
positive diagnostics. JSON data, finite byte requests, manifests and final stream
text remain distinct.

Renderer helpers can import `JsonData<Dto>` from the package root to name the
readonly JSON projection passed to `runner` and `writeRunner` text callbacks.

## Private producer/consumer seams

| Source and symbol | Producer / owner | Consumer | Boundary obligation |
| --- | --- | --- | --- |
| internal/registry: register(CliOptions) → Registry | registry-parser | createCli/runtime-composition | Family/doctor/graph/input/reference shape validation; no host/app acquisition |
| internal/registry: resolve(Registry,argv) → Resolution | registry-parser | runtime-composition | Offline/leaf/invalid union; derived input inventory |
| internal/registry: ParsedInvocation | registry-parser | execution-lifecycle | Validated registered command + parsed input; retains family/code/globals |
| internal/execution: execute(invocation,resolvedRequest,contexts,postOperation) → CompletedExecution | execution-lifecycle | runtime-composition | Local/schema errors before acquisition; shared twin preparation |
| internal/execution: ExecutionResult / OperationOutcome | execution-lifecycle | post-operation hook, response-assembly | Application effects checked; private provenance separate from reports |
| internal/execution: ExecutionResult.renderPrimary() → string | execution-lifecycle | response-assembly | Exact runner/level renderer closed over validated DTO or binary summary only; invoked after release and bounded by delivery |
| internal/execution: unknownAcknowledgment | execution-lifecycle | execution failure handling | Registered path + optional payload hash only; no invented IDs or input secrets |
| internal/validation: contractCheck / ContractError | kernel-values (public constructors a handler calls) | execution-lifecycle | A constructor's TypeError becomes a ContractError (still a TypeError, same message); execution classifies an escaped one as KERNEL_CONTRACT without changing the observed effect |
| internal/runner-modules: defaultExport, payloadModule, schemaResult | execution-lifecycle | local input and reference validation | One lazy-module and Standard Schema result interpretation for execution and example checks; issues bounded by the error catalog |
| internal/execution: PostOperationHook → PostOperationFacts | runtime-composition implements hook | execution-lifecycle invokes before finalizer | Collect guidance and capture the app-dependent artifact policy while app is alive; retain detached immutable facts; no artifact filesystem work |
| internal/execution: CompletedExecution | execution-lifecycle | runtime-composition | Hook status and secondary failures; acquired context released exactly once after hook settles |
| internal/artifacts: captureArtifactPolicy → CapturedArtifactPolicy | artifact-delivery | runtime-composition post-operation hook; static policy for routes that never reach the hook | Shape-checked detached snapshot or deferred fixed-cause failure; no host access |
| internal/artifacts: resolveArtifactPolicy(policy,host,signal) → ResolvedArtifactPolicy | artifact-delivery | internal/artifacts deliver, only when an artifact is needed | After release: canonicalize, refuse forbidden containment before creating anything, ensure only the configured root, classify fixed causes; cancellation stays KERNEL_CANCELLED |
| internal/invocations: validationWriteHint(registry,parsedInvocation) → Hint \| undefined | registry-parser | runtime-composition after a successful twin, before arbitration | Rebound, reparsed faithful replay of original inputs as the write; omitted for stdin, supplied secrets, nonempty passthrough or an oversized reference |
| internal/help: referencePaths(cli,selection) | help-reference | reference rendering and validation | Full registry or selected leaves plus generated twins, ancestors and root; refuses roots, groups and unknown paths |
| internal/runtime: runProduction(cli,request,{ format? }) | runtime-composition | runCli; runForTest with a requested format | One pipeline; a selected format changes only the final representation |
| internal/artifacts: writeArtifact | artifact-delivery | internal/artifacts deliver and deliverBinary | One atomic writer for spill/out/binary; canonical roots, symlinks, a caller-named destination replaced and a content-addressed one reused or refused, actual hash/bytes |
| internal/input-model: artifactEligible(spec, level) | registry-parser | checkCaller | The one test for a planned large selection: declared `output`, or a selected artifact-eligible level; only such a selection saves text with `--out` |
| internal/artifacts: deliverBinary | artifact-delivery | internal/artifacts deliver | Finite request always becomes artifact; no inline/raw-stream path |
| internal/response: arbitrate(ArbitrationInput) → ArbitratedGuidance | response-assembly | runtime-composition | Sole handler + local/authoritative candidate arbiter; handler hint, then rule hint, then optional generated fallback; required conflict sink |
| internal/response: assembleResponse(execution,options) → AssembledResponse | response-assembly | runtime-composition invokes; artifact-delivery consumes result | Central doctor, primary/secondary precedence and rendered primary text; retained effect/recovery and selected structured guidance; no final byte-bound claim |
| internal/response: AssembledResponse | response-assembly | internal/artifacts deliver | Branded envelope + primary text + structured guidance + optional separate binary request; sufficient retained facts for bounded fallback without another arbitration |
| internal/artifacts: validateOutputBudget(budget?) → Bytes | artifact-delivery | runtime-composition before execution | Default 32768; reject configured budgets below 8192 before handlers/context acquisition |
| internal/response: textSections(response) → { lead, body, trail } | response-assembly | renderResponse; internal/artifacts deliver | One text line layout; `body` (primary text, a failure's issues and details) is the only part delivery may cut |
| internal/artifacts: deliver(AssembledResponse,options) → RunResult | artifact-delivery | runtime-composition for every response class | Combined-stream serialized UTF-8 bound, inline/spill/out/binary selection, lazy policy preparation, spill metadata, truthful manifests, a bounded text excerpt between partial-output notices (head, or tail for outcome commands) unless the caller selected an artifact-eligible level, `--out` or a binary export, the command's failure detail limit, emergency fallback and final bounded RunResult construction |
| internal/brand: Brand | kernel-values and owning validated boundaries | all owners | Unexported unique symbol; brands only after runtime checks |

The erased runner's renderer is private state retained by execution-lifecycle's
checked wrappers. ExecutionResult.renderPrimary is the canonical data-closed invocation seam.
Response-assembly must consume the exact retained pairing, not
invent an exported `(JsonValue) => string` escape hatch. Runtime-composition is
responsible for passing post-operation candidates and handler guidance into the
sole arbiter after execution finalizes, invoking assembleResponse, then passing its
AssembledResponse to artifact-delivery deliver with the retained policy. Assembly
never writes artifacts or constructs the final bounded RunResult. Delivery never
selects guidance again; it preserves the assembled primary classification and
known effect/recovery when spill or serialization fails.
If the policy resolver fails after guidance collection, the hook returns the
accumulated guidance with a deferred policy failure; delivery reports it only when
a response needs an artifact. Failed hook results may retain partial facts too.
Preserve those candidates and the known outcome; use bounded failure output without
inventing an artifact directory. Decoder/renderer maps are private implementation
state owned by execution-lifecycle.

## Verification ownership

| Acceptance outcome | Current compiler evidence | Runtime proof owner / named family |
| --- | --- | --- |
| runner-variants | runner-positive/negative, family controls | execution-lifecycle: tests/execution.test.mjs |
| typed-rendering | runner-positive/negative; distinct level DTOs | response-assembly: tests/response.test.mjs; text/JSON parity in pilots |
| canonical-effects | response-positive/negative, isolated Any* controls | execution-lifecycle + response-assembly + artifact-delivery: execution/response/delivery families |
| guidance-ownership | response-positive/negative; evaluator handler:never and private branded arbitration | guidance-candidates + response-assembly: tests/guidance.test.mjs, tests/response.test.mjs |
| artifact-request-types | delivery-positive/negative; finite bytes, required summary/media/basename and --out | artifact-delivery: tests/delivery.test.mjs |
| contract-inventory | This exhaustive value/type/seam owner table | final-verification reconciles actual package exports and all owners |

Registry/help/runtime/process/testkit owners additionally prove tests/registry,
help, process and distribution families from the governing matrix. Local/remote
pilots prove composition through real executables. Private/dependency-free package,
no eager heavy imports, no handler/process output, literal/brand/Any* controls and
single arbitration remain global or context-scoped ratchets. Final verification
must reject leftover stubs, missing owner exports and unproven mandatory bounds.

## Ownership repair against approved criteria

Checked saved workflow revision 6 directly: node-host `host-exports` and
`clock-hosts` require both real and test hosts, including createTestHost. The
consumer-testkit context consumes that implementation and owns runner-neutral
cases and execution helpers. Package subpath placement does not change ownership.
Response-assembly `response-wiring-owner` requires an assembled response consumed
by artifact-delivery. Artifact-delivery `serialized-budget` and
`delivery-wiring-owner` require the final byte-bound path for success, usage,
domain failures, conflicts and secondary delivery failures. The explicit
assembleResponse → AssembledResponse → deliver signatures implement that contract
split; all three stages now have implemented production callers.

Conflict entries retain instruction plus handler ownership or candidate
command/rule provenance. Both the conflict sink event and private
arbitration result carry these same entries; no detached instruction-only list
loses competing provenance. The delivery compiler controls exercise the typed
production handoff, partial policy-failure facts and conflict provenance.
