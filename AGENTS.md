# Library changes

Ship every behavior change in `src/` and `ocaml/lib/` together with a case in
the [parity check](ocaml/test/interop.mjs) that fails before the change and passes
after it. The two APIs can follow their own language conventions.

See [HANDOFF.md](HANDOFF.md) for setup, ownership and the registered checks.
