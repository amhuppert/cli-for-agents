set -euo pipefail
notebook="$(realpath "$1")"
dir="$(mktemp -d "$PWD/notebook-test.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
cd "$dir"
mkdir notes
"$notebook" note check n1 --text='A note' >check
test ! -e notes/n1
grep -q 'state: valid' check
printf '%s' '{"text":"A note"}' | "$notebook" note add n1 --file=- >added
test "$(cat notes/n1)" = 'A note'
grep -q 'effect: applied; recovery: note n1' added
if "$notebook" note add n1 --text=changed >out 2>err; then exit 1; else test $? = 1; fi
test ! -s out
grep -q 'effect: not_applied' err
test "$("$notebook" note show n1)" = 'A note'
"$notebook" note show n1 --out=copy >receipt
cmp .notebook-output/copy <(printf 'A note\n')
grep -q 'artifact:' receipt
"$notebook" note show n1 --out=copy >/dev/null
ln -s ../notes .notebook-output/link
if "$notebook" note show n1 --out=link/escaped >out 2>err; then exit 1; fi
test ! -e notes/escaped
grep -q KERNEL_OUTPUT err
ln -s ../missing .notebook-output/dangling
if "$notebook" note show n1 --out=dangling >out 2>err; then exit 1; fi
test ! -e missing
printf 'unrelated' >.notebook-output/taken
if "$notebook" note show n1 --out=taken --json >out 2>err; then exit 1; fi
test ! -s err
grep -q KERNEL_OUTPUT out
test "$(cat .notebook-output/taken)" = unrelated
if "$notebook" note show >out 2>err; then exit 1; else test $? = 2; fi
grep -q KERNEL_USAGE err
if "$notebook" note show n1 --root=missing --json >out; then exit 1; else test $? = 3; fi
grep -q '"doctor"' out
printf '%s' '{}' | "$notebook" note check n2 --text='X' --file=- >/dev/null
printf '%s' 'Notebook process checks passed.'

