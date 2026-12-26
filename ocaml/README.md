# cli_for_agents for OCaml

Build local command-line tools that agents can call. The library handles typed
inputs, progressive help, validation twins, guidance, bounded output and recovery
after writes. It runs in a native Unix process. Node is only needed for the
optional comparison with the TypeScript library.

The [public interface](lib/cli_for_agents.mli) describes the API. The
[notebook](example/notebook.ml) is a complete example with a local store.
The [repository's operating envelope](../ENVELOPE.md) applies to both ports.
Command declarations and handlers are trusted, while argv, environment, stdin
and files are external inputs. Independent invocations may overlap.

## Build and run

From this directory, use a 64-bit OCaml 5.1+ switch, Dune 3.11+, Yojson,
Digestif and Dtoa (at least 0.3.3). With an initialized opam installation you can create a local switch.

```sh
opam switch create . 5.4.0 --no-install
eval "$(opam env)"
opam install . --deps-only --with-test
dune build @all
dune runtest
```

Try the notebook with an empty directory.

```sh
notes=$(mktemp -d)
dune exec example/notebook.exe -- note add --help
dune exec example/notebook.exe -- --root="$notes" note check n1 --text='Buy tea'
dune exec example/notebook.exe -- --root="$notes" note add n1 --text='Buy tea' --json
dune exec example/notebook.exe -- --root="$notes" note show n1
```

To use the library in another local project, run
`opam pin add cli_for_agents /absolute/path/to/ocaml -k path` in that project's
switch. Add `cli_for_agents` to the executable's `libraries` stanza.

## A small command

```ocaml
open Cli_for_agents

let greeting =
  let open Input in
  let+ who = optional (arg "who" "Name." (string ()))
  and+ loud = default "false" (flag "loud" "Uppercase the greeting." bool) in
  let line = "Hello, " ^ Option.value ~default:"world" who in
  if loud then String.uppercase_ascii line else line

let greet =
  command ~context:none ~input:greeting ~examples:[(["Ada"], "Greet Ada.")]
    (doc "greet" "Print a greeting.")
    (read (lazy (fun _ () line ->
         ok (data ~text:Fun.id (fun s -> `String s) line))))

let () =
  main (create ~name:"hello" ~version:"1" ~globals:(Input.pure ())
          ~doctor:["greet"] ~artifacts:{directory="output"; forbidden_roots=[]}
          [greet])
```

`hello greet Ada --loud` prints `HELLO, ADA`. Add `--json` to get a single
envelope on stdout. Supply an actual diagnostic read for `doctor` in an
application with external dependencies. The framework includes its invocation
on connection errors.

## API choices

* **Inputs produce values.** A generic flag map would force each handler to
  perform lookups and conversions. Instead, `let+` and `and+` assemble a record,
  tuple or domain value of your choice. The same declaration supplies the
  parser, help, examples and invocation checks. Use `Input.enum` to map spellings
  directly to variants. The `Id` functor gives identifiers from different
  domains distinct types. Defaults use argv spelling and are checked when declared.
  String lengths use UTF-16 code units for compatibility. File limits use bytes.
* **A command owns its dependencies.** Each leaf packages a typed context
  provider with its input and action. Different leaves can use different app
  types in one registry. For testing, construct the command with a test context.
  Keep input projections pure and put expensive setup inside the lazy handlers
  or provider. Help, version and parse refusals never acquire the application.
* **Validation shares a preparation function.** The lazy payload decoder returns
  an OCaml value or a list of schema issues. A mutation's check prints the
  payload hash and optional JSON preview. The application can prepare an opaque
  value such as a closure. Only the corresponding commit function receives it.
  Supply `prepared ~text` to customize the check's text while keeping its JSON
  preview, and `payload ~combined_why` for schema errors on merged inputs.
  Every write prepares again. Preparation must be free of durable changes.
* **Write reports preserve uncertainty.** `Applied` needs at least one reported
  recovery ID and can carry a failed result. `Not_applied` and `Unknown` can
  carry only failures. Build recovery values before dispatch. An exception after
  dispatch starts yields an unknown acknowledgment with the registered path
  and optional payload hash. A subsequent rendering or artifact failure keeps
  the observed operation and recovery IDs.
* **References are checked against the registry.** Pass argv tokens without
  the executable to `request.read` or `request.write`. Read-only references
  are required for paging, elision and error continuations. The renderer
  preserves shell token boundaries. Never pass credentials in a suggestion.
* **The runtime owns delivery.** Context hooks can inspect `report.operation`
  and the `Reply` projections, evaluate rules, and resolve artifact policy while
  the app is alive. Release runs before text rendering and publication. Use
  immutable values in renderers. Supply `on_conflict` when using guidance rules.
  `Reply.guided` tells a callback whether the handler supplied guidance.
  An instruction suppresses hints and distinct instructions yield a stop verdict.

## Operational details

`run` returns both streams, an exit code and the delivered envelope. `main`
handles Unix signals, output and process exit. Cancellation is cooperative.
Poll `request.cancelled ()` in long operations and use the cancellation callback
in dynamic help providers. `Host.unix` handles real files. `Testing.fixture`
provides virtual files, stdin, a clock and a call log.

The combined stream limit defaults to 32,768 bytes with an 8,192-byte floor.
A command can override the budget with `~max_bytes`. Text failures normally get
four body lines and 2,048 bytes. Set `~failure_detail` to replace both with a
byte allowance. The separate four-secondary-failure limit still applies.
Automatic overflow saves the complete reply when storage is configured.
Text retains a query head or an outcome tail. Pass `main ~on_spill` to observe
unplanned spills, including failed saves.

JSON reads (including checks) accept `--out` at every level. Text exports
require eligible output. The runtime creates the artifact directory on demand.
An explicit destination replaces an ordinary file within it. Names beginning
with 64 lowercase hex digits and a hyphen are reserved for automatic artifacts,
which reuse only identical files. Binary exports always save their bytes.
The caller owns cleanup.

Use `Ecma.encode` with `Ecma.bytes`, `Ecma.data` or `Ecma.structural` for
JavaScript number spelling, string escapes and ordered reply data. The last
form prints indented JSON in text mode. `Ecma.refuse` preserves the paired
details-first error layout. `Input.matching` pairs a predicate with the
pattern printed in help.
See the [protocol contract](../docs/design/public-contract.md) for the exit
taxonomy, guidance order and artifact fields.

The OCaml port uses synchronous functions and `Lazy.t`. Standard Schema,
JavaScript import checks, Node compile caching and npm packaging are specific
to the TypeScript package. OCaml patterns use `Str` syntax and match the
entire token. URLs are checked as absolute URLs without browser normalization.
JSON uses `Yojson.Basic.t` and duplicate object keys are rejected. A file-only payload is hashed byte
for byte. For wrapped or merged text the hash covers compact OCaml JSON.
Number spellings and object key order can differ between serializers. Use
the same payload file alone when two clients must agree on its exact hash.

## Verification

`dune runtest` checks the public API, compiles examples of valid and invalid
uses, and exercises the native process. To use the seven reusable checks, run each named closure returned by
`Testing.contract_tests cli (Testing.contract_fixtures cli)`. The offline case
uses your registry. Replace the other fixture callbacks to exercise your own
application paths.

For a differential check, build the TypeScript package from the repository
root with `npm ci` and `npm run build`, then run `dune build @all` and
`node test/interop.mjs` from this directory. This compares shared invocations
in both formats, including the hash and replay hint on a generated check,
and feeds each version's JSON to the other decoder.
