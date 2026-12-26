#!/usr/bin/env bash
set -euo pipefail

# A behavioral comparison alone cannot detect an unexercised addition.
target="${TARGET_BRANCH:-main}"
if ! git rev-parse --verify --quiet "$target^{commit}" >/dev/null; then
  target="origin/$target"
fi
if ! base="$(git merge-base HEAD "$target")"; then
  echo 'Fetch the target branch and its history or set TARGET_BRANCH to its local ref.' >&2
  exit 1
fi
paths="$(git diff --name-only --no-renames "$base" -- src ocaml/lib ocaml/test)"
paths+=$'\n'"$(git ls-files --others --exclude-standard -- src ocaml/lib ocaml/test)"
if grep -Eq '^(src/|ocaml/lib/)' <<<"$paths"; then
  for pattern in '^src/' '^ocaml/lib/' '^ocaml/test/([^/]+-)?interop\.mjs$'; do
    if ! grep -Eq "$pattern" <<<"$paths"; then
      echo 'Include both library implementations and an interop case in the same change. See AGENTS.md.' >&2
      exit 1
    fi
  done
fi

scripts/validate/build.sh
scripts/validate/ocaml.sh test/peer.exe
exec node ocaml/test/interop.mjs
