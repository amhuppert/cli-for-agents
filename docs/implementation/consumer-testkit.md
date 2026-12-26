# Consumer contract testkit

## Public execution and evidence

`runForTest(cli, argvOrInvocation, { host, format, contexts?, env? })` runs the same
production pipeline as `runCli`. The host accepts the public `Host` interface,
including both real `nodeHost()` and in-memory `createTestHost()` capabilities. Omit
contexts to retain real providers; supply the complete bound map to substitute
concrete services for one invocation. Services may use real stores or transport.
Overrides do not replace the original CLI's providers. Invocations are rebound
against the CLI's registry before argv derivation. No handler is rerun to capture a
second format.

`format` selects only the final representation; argv is never rewritten. One valid
`--json`, `--json=true` or `--json=false` before `--` that contradicts `format`
throws `TypeError("Input conflicts with test format.")` before host access or
handler loading. Absent, malformed or duplicate format flags are not a test-call
conflict: they run as written, so a test can inspect the resulting `KERNEL_USAGE`
failure in either representation. Tokens after `--` are data, not format flags.

`createTestHost({ files, directories, stdin, now })` is a virtual POSIX filesystem.
Seeded files create their parent directories; `directories` seeds explicit empty
ones (a file colliding with a directory is a setup error), and seeding records no
calls. The kernel creates the configured artifact directory on demand through
`Host.files.ensureDirectory`, so a test needs no seeded artifact directory. Seed one
only to exercise a specific state, such as a file where the directory should be.
Ambient disk state is never visible to the in-memory host.

Results include bounded streams/exit code, a discriminated JSON envelope for JSON
runs, delivery manifests for either format, host calls, and typed handler/context,
arbitration and guidance events. Private request-local observation records existing
runtime facts. Host wrappers isolate concurrent calls, including shared hosts.
Artifact bytes remain available through the injected host. Guidance firing events
are the validated batch's firing records; conflict events are recorded when the
real conflict sink is invoked. A `command.resolve` event names the leaf a run resolved to and its selected level, so
evidence can be checked against the invocation it claims. An `output.spill` event
carries the same `Spill` facts as `onSpill`. It is recorded whenever a command's
response exceeded its budget at a selection nobody planned to be large, whether or
not the application supplies that callback. Lifecycle events indicate attempted calls, including
calls that throw. They do not claim external durable logging succeeded.

`runForTest(cli, argv, { format: "json" })` counts as `--json` for `--out`
acceptance, so `--out <name>` on a default read needs no second format flag.

`expectBounded` checks UTF-8 bytes across both streams, including the exact bound.
`expectLazy(command, cli?)` exercises command help, version, exit-codes and a parse
refusal without handler loads or context acquisition. The refusal spelling cannot
be declared under the input name grammar. Commands must already be registered;
omitting cli uses their most recent registration. Pass cli explicitly for commands
shared by several registries. Distribution guards separately own import graph
checks; this helper observes runtime lazy loads.

## Inherited cases

The testing export supplies `ContractFixtures`, `ContractEvidence`, `ContractCaseName`,
`JsonTestRun`, `createContractFixtures` and `contractTests`. Cases are independent
async functions and import no assertion/test-runner dependency:

```ts
for (const check of contractTests(cli, consumerFixtures)) {
  test(check.name, check.run); // use the consumer's own runner
}
```

`createContractFixtures(cli)` creates fresh public-runtime/host fixtures. Its offline
scenario targets the supplied consumer registry. Its other six scenarios are
canonical in-memory runtime controls. Constructing the inventory executes no
handler. To claim coverage of a consumer's domain/transport paths, provide all
eight typed callbacks; each owns its setup, fresh services/hosts, execution and
cleanup. Fixture setup failures propagate unchanged, so they cannot masquerade as
named contract assertion failures.

| Stable case name | Required scenario and assertions |
| --- | --- |
| `offline-paths` | Help throughout the registry, version, catalog and usage refusal; no handler load/context acquisition; bounded output. |
| `schema-issue-survival` | Invalid Standard Schema payload; exact issue message/path in JSON and message in text; exit 2 before context acquisition. |
| `single-guidance-arbitration` | Different handler/rule instructions; exactly one arbitration and one conflict retaining both instructions, firing evidence, stop instruction and exit 1. |
| `unknown-totals` | Inline truncated page; unknown total without invented count, exact returned count and read continuation. |
| `shell-safe-references` | Delivered hint and rendered invocation; independent shell-subset decoding preserves original tokens and rejects expansion/operators, unquoted reserved words and assignment-like executables. |
| `unicode-spill` | Inline JSON at the exact byte bound and one astral character over it; code-unit length fits while UTF-8 exceeds the bound; manifest and full artifact bytes match the original response; spill metadata reports the attempted bytes and budget, with no `KERNEL_OUTPUT` issue. |
| `operation-recovery` | Applied/unknown operation followed by artifact write failure; known effect/recovery and required instruction survive JSON/text delivery with output failure. |
| `default-level-inline` | One worst-case run per query command (`effects: "read"`, query presentation, no spec-level `output`) at its default selection, in text and JSON: each run is in its stated format, resolved to that command with no level selected, loaded its handler, exits 0, stays within the command's own budget, writes no artifact and records no `output.spill` event. Each required query has a run or an `unverified` entry. A spec declaring `artifact-eligible` or `binary` is exempt. Listing an exempt command under `unverified` fails as stale. |

The library cannot know a consumer's worst-case inputs, so the default
`default-level-inline` evidence is empty and the case fails naming every required query
command still unproven: `No worst-case run for query commands ["run show"]`. Supply
the run that returns the command's largest default-level result (the longest
summaries, the widest page), or write the command under `unverified` in your own
test file while you build that run:

```ts
'default-level-inline': async () => ({
  runs: [{ command: 'run show', text: await runForTest(cli, ['run', 'show', id], { host, format: 'text' }),
    json: await runForTest(cli, ['run', 'show', id], { host, format: 'json' }) }],
  unverified: ['run list'],
}),
```

`tests/fixtures/testkit-invalid.mjs` deliberately corrupts one invariant in each
public-runtime evidence object. The tests require each rejection's named reason,
not just any thrown error. The positive controls execute every scenario first.
No suppressed diagnostics or fabricated brands are used by TypeScript fixtures.

Distribution-guards, local-pilot and remote-pilot own invoking this interface from
their later executable fixtures. This context implements and tests that callable
surface; it does not claim those later executable runs have happened.

## Disclosure exceptions

`DisclosureException` is a JSON record with required `command`, nonempty
`extraFields`, `rationale`, and `deleteWhen`. No production exception is granted
here; a consumer passes its own inventory, which starts empty. Records have this
shape:

```json
{
  "command": "inspect",
  "extraFields": ["receipt"],
  "rationale": "Temporary compatibility disclosure for the existing reader.",
  "deleteWhen": "The reader retrieves receipts from artifacts."
}
```

Call `expectDisclosureParity(cli, inventory, observations, options?)` with the
actual JSON/text runs and their disclosed field inventories. Each observation
contains command, textFields, jsonFields, text and json. JSON-only extras must
exactly equal the inventory entry. Unknown commands, duplicates, missing
rationale/deletion condition, empty fields, unused entries, fields that no longer
differ, and uncovered differences fail, and each message names the command,
exception or field involved. Field differences are collected across all
observations and reported in one error, in command-path order:

```text
disclosure: parity differs for 2 commands:
"items list": text-only ["summary"]; unlisted JSON-only ["receipt"]
"items show": stale exception fields ["legacy"]
```

Pass the conditions verified as satisfied in `options.satisfiedDeletionConditions`;
matching entries must then be deleted.

The helper validates the inventories you supply and the byte bounds, not the
semantic equivalence of arbitrary text. It cannot see a fact that text states only
in prose. Derive each field inventory independently from its own projection, and
add direct assertions for prose-only facts. Building the text inventory by
searching the text for JSON leaf values does not check both directions: it can
never find a text-only fact, so a pass would overstate what was verified.

Every observation checks both streams against the CLI's configured budget. The
inventory accepts no bound override or disable switch. Compiler fixtures separately
reject missing metadata, empty extra-field tuples, missing scenarios and text
capture masquerading as a JSON envelope.
