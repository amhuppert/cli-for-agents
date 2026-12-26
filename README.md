# cli-for-agents

Build command-line tools for AI agents with TypeScript or
[native OCaml](ocaml/README.md). The two packages share a protocol and
[executable parity checks](ocaml/test/interop.mjs). The OCaml package includes
a [runnable notebook](ocaml/example/notebook.ml).

One command declaration supplies typed inputs, parsing, help and invocation
references. The runtime owns lazy execution, guidance arbitration, bounded output,
artifacts and process draining. The TypeScript package has **no runtime package dependencies**.

Start with [adding a command](docs/implementation/add-a-command.md). Read the
[public contract](docs/design/public-contract.md) for API guarantees and
[ENVELOPE](ENVELOPE.md) for the conditions this code is built for — and the ones it
will never meet. [HANDOFF](HANDOFF.md) orients the next implementer.

## TypeScript package surfaces

| Import | Purpose |
| --- | --- |
| `cli-for-agents` | `commandsFor`, command/group/flow declarations, inputs/results, pages, finite binary requests and checked values |
| `cli-for-agents/runtime` | `createCli`, `runCli`, `main`, Node host, help, reference generation/checking and envelope decoding |
| `cli-for-agents/guidance` | Hints/instructions, rule definitions and candidate evaluation |
| `cli-for-agents/testing` | Injectable test host, production-runtime observations and eight inherited contract cases |

The [complete inventory](docs/implementation/api-inventory.md) maps all 44
functions and two constants to owners. Internal paths are private. The package
emits ESM and declarations; consumer applications can bundle into one executable.

## Fitting a response to the output budget

Use `fitPage` when a command returns a page alongside other data. Supply the
command's output budget and use the same data builder and text renderer as the
handler.

```ts
const page = fitPage({
  items, total, more, reveal, detail, budget,
  respond(findings) {
    const data = auditResponse(findings);
    return { data, text: renderAudit(data) };
  },
});
return { ok: true, data: auditResponse(page) };
```

The fitter measures compact JSON and printed text, including the continuation,
and reserves room for the envelope. Omit the response's `text` to use indented
JSON. A withheld row carries its detail read and its zero-based `sourceIndex` in
`items`, so the response can include the corresponding handle. Commands that
return the page directly can supply `text(page)` instead.

For a whole-record command, declare `output: "artifact-eligible"` to plan for
large default results. `onSpill` skips this planned output, and the
`default-level-inline` contract requires evidence only for queries with a bounded
default.

Use `printedTextBytes(text)` to fit a handler's rendered text to a byte budget such
as `failureDetail`. It counts UTF-8 bytes after delivery trims the end and quotes
reserved labels, including the final newline of a nonempty body.
`isReservedLabelLine(line)` checks one line for the same reserved prefix. OCaml has
[the same helpers](ocaml/README.md#operational-details).

## Develop and verify

Set up [OCaml and its dependencies](ocaml/README.md#build-and-run). Use Node 20+, npm and the lockfile for TypeScript. TypeScript 5.9.3, esbuild 0.25.12,
`@types/node`, Zod 4.6.5 and `@standard-schema/spec` 1.0.0 (schema compatibility
fixtures) and yalc 1.0.0-pre.53 (local-publication tests) are **development-only**
dependencies; the emitted package imports none of them.

```sh
bash scripts/worktree-init.sh
cctl validate run typecheck --scope full --queue-if-busy
cctl validate run build --scope full --queue-if-busy
cctl validate run test --scope full --queue-if-busy
cctl validate run ocaml --scope full --queue-if-busy
cctl validate run parity --scope full --queue-if-busy
```

Build emits `dist`. Typecheck runs ten isolated positive compiler programs before
negative misuse fixtures. Test compiles first and runs all test files with one
worker. In a behavior change's red/green loop, select one exact file:

```sh
cctl validate run test --queue-if-busy -- tests/execution.test.mjs
```

The wrappers can also run directly:

```sh
bash scripts/validate/typecheck.sh
bash scripts/validate/build.sh
bash scripts/validate/test.sh
bash scripts/validate/ocaml.sh
bash scripts/validate/parity.sh
bash scripts/validate/test.sh --test-name-pattern='outcomes survive' tests/outcomes.test.mjs
```

Tests print a count summary on success and complete diagnostics on failure. An
empty selection or a filter that executes no tests fails. Explicit file paths
are checked before compilation; quote each path and the test-name pattern.

`CommandCenter.json` registers these commands; `cctl validate list` shows the live
registry. Full distribution tests require the Node 20, Node 24 and Bun 1 executables
pinned in [runtimes.json](scripts/distribution/runtimes.json); only the major version
must match. Missing runtimes fail. The [distribution guide](docs/implementation/distribution-guards.md)
describes CI provisioning, executable bundling and the bundle-size/import
guards. CC manages git lifecycle actions.

## Use it from another local project

Command Center pins the OCaml package by Git commit. See [HANDOFF](HANDOFF.md)
for the update process. For TypeScript, consume a fresh private snapshot with
[yalc](https://github.com/wclr/yalc) (tested with 1.0.0-pre.53). Packing runs the
`prepack` hook, which deletes `dist` and rebuilds it from source; a failed build
fails the pack, so a stale or partial `dist` never ships. yalc runs that hook only
when scripts are enabled, so publish with `--scripts` and do not use bare
`yalc push`, which defaults to scripts off.

```sh
# In this repository, after installing development dependencies:
npm ci
npm exec -- yalc publish --private --scripts

# In the consumer (yalc on PATH, or npx yalc@1.0.0-pre.53), the first time:
yalc add cli-for-agents && npm install
# After each later publication:
yalc update cli-for-agents && npm install
```

Consumers compile against the shipped declarations only; with
`exactOptionalPropertyTypes`, Zod and other Standard Schema v1 libraries assign to
`StandardSchema` directly, without an adapter. Owner-controlled consumers migrate
across breaking changes in their own rollouts; see the
[consumer migration guide](docs/implementation/consumer-migration.md).

## Run the pilots

The local pilot uses a real finite JSON workspace. Its test builds the executable:

```sh
cctl validate run test --queue-if-busy -- tests/pilots/local.test.mjs
node .cc/temp/local-pilot/bundle/workspace.mjs init --json
```

Set `WORKSPACE_HOME` to the returned root, then run:

```sh
node .cc/temp/local-pilot/bundle/workspace.mjs query --json
node .cc/temp/local-pilot/bundle/workspace.mjs show n1 --context --full
```

See [local instructions](examples/local-workspace/README.md) for structured
read/validate/apply, scalar updates, raw file/stdin ingestion and binary exports.
The [remote pilot](examples/remote-service/README.md) is a thin client with lazy
application-owned HTTP transport:

```sh
node examples/remote-service/cli.mjs doctor --json
cctl validate run test --queue-if-busy -- tests/pilots/remote.test.mjs
```

The remote test bundles the actual CLI and runs it against an ephemeral loopback
service, including disconnect, cancellation, rule guidance and recovery.
`examples/notebook` remains a compile-only type fixture with deliberate stubs.

## Install the agentic-engineering-principles plugin

The repository is a plugin marketplace for Claude Code and Codex. Author skills
in `plugins/claude/agentic-engineering-principles-plugin/skills/`, including each
skill's `agents/openai.yaml` metadata for Codex. With `skill-sync` installed on
`PATH`, regenerate the Codex skills after source edits:

```bash
npm run plugin:sync
```

The script runs `skill-sync skills --override` against the plugin skill trees,
converting frontmatter and copying support files. Codex skills are generated;
edit the Claude source and rerun the script. Plugin manifests and marketplace
entries remain separately maintained: `skill-sync plugin` emits a root
`plugin.json`, whereas this repository uses `.codex-plugin/plugin.json`.

```bash
# Claude Code
/plugin install agentic-engineering-principles --marketplace amhuppert/cli-for-agents

# Codex, from a local checkout
codex plugin marketplace add /path/to/cli-for-agents
codex plugin add agentic-engineering-principles@cli-for-agents
```

## Delivered scope

Plain and structured reads, scalar and prepared payload writes, typed contexts,
strict generated inputs, progressive help, bounded guidance, atomic artifacts,
finite binary output and real Node process delivery are implemented. Default
output is 32,768 serialized UTF-8 bytes across both streams; configured budgets
must be at least 8,192 bytes. Artifact directories are explicitly configured or
resolved from application state; the kernel creates a missing directory only when a
response actually needs an artifact.

The package remains private and unpublished; owner-controlled projects consume
local snapshots. Consumer migration/wire cutover,
Commander replacement, optional HTTP/job/gate/identity/
digest kits, live progress, streaming exports, interactive/ANSI/TTY behavior and
raw stdout escape hatches are excluded. The pilots make no kb/cctl migration,
SQLite, production deployment or crash-recovery claim.
