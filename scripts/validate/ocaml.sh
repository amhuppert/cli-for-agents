#!/usr/bin/env bash
set -euo pipefail

# Prefer the local switch, then an active toolchain (including CI), then
# Command Center's shared switch. Validation never installs or changes a pin.
if [[ -x ocaml/_opam/bin/dune ]]; then
  export OPAM_SWITCH_PREFIX="$(cd ocaml/_opam && pwd -P)"
  export PATH="$OPAM_SWITCH_PREFIX/bin:$PATH"
elif ! command -v dune >/dev/null; then
  export OPAM_SWITCH_PREFIX="$HOME/.local/share/cc-ocaml/root/cc"
  export PATH="$OPAM_SWITCH_PREFIX/bin:$PATH"
  command -v dune >/dev/null || { echo 'Install OCaml dependencies as described in ocaml/README.md.' >&2; exit 1; }
fi

if [[ $# == 0 ]]; then
  # The parity check may be building its peer in ocaml/_build concurrently.
  mkdir -p .cc/temp
  exec dune build --root ocaml --build-dir "$PWD/.cc/temp/ocaml-validation" @all @runtest
fi
exec dune build --root ocaml "$@"
