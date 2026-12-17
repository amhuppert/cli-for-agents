set -euo pipefail
compiler="$1"
library="$(dirname "$2")"
dir="$(mktemp -d "$PWD/signatures.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
cat > "$dir/base.ml" <<'EOF'
open Cli_for_agents
module Note = Id (struct let name = "note" end)
module Job = Id (struct let name = "job" end)
let show = Note.to_string (Note.of_string "n1")
let more (read : read invocation) = page ~more:read []
let save data = Applied (recovery ("note", "n1") [], ok data)
let deny e = Not_applied (refuse e)
let put data = write (lazy (fun _ _ _ -> save data))
EOF

# Check the environment and all positive counterparts first.
typecheck() {
  "$compiler" -stop-after typing -I "$library" -c "$1"
}
typecheck "$dir/base.ml"
reject() {
  cp "$dir/base.ml" "$dir/invalid.ml"
  printf '%s\n' "$1" >> "$dir/invalid.ml"
  if typecheck "$dir/invalid.ml" >"$dir/result" 2>&1; then
    echo "Unexpectedly typechecked $1" >&2
    exit 1
  fi
  sed 's/Cli_for_agents\.//g' "$dir/result" | grep -Fq "$2" || { cat "$dir/result" >&2; exit 1; }
}
reject 'let show = Note.to_string (Job.of_string "j1")' 'Job.t'
reject 'let more (r : write invocation) = page ~more:r []' 'read invocation'
reject 'let deny d = Not_applied (ok d)' 'refusal'
reject 'let put d = write (lazy (fun _ _ _ -> ok d))' 'commit'
reject 'let save d = Applied ([], ok d)' 'recovery'
echo 'OCaml signature checks passed.'
