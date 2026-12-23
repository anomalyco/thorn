#!/usr/bin/env bash
# Help must work without a store, and child arguments must not be eaten by Thorn.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/lib.sh
cli=$PWD/bin/thorn
export THORN_TEST_CLI=$cli
tmp=$(mktemp -d "$PWD/.cache/output.XXXXXXXX")
export tmp
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
export HOME=$tmp THORN_HOME=$tmp/data THORN_OFFLINE=1 TERM=xterm-256color
unset NO_COLOR THORN_REGISTRY THORN_VERBOSE
hello_registry "$tmp/registry"
export THORN_REGISTRY=$tmp/registry
cd "$tmp"
for cmd in search info registry sync rollback upgrade run shell versions install list uninstall plan build why lock update gc pack restore; do
  "$cli" help "$cmd" > help
  "$cli" "$cmd" --help | cmp - help
  grep -Fq "thorn $cmd" help
done
[[ ! -d $THORN_HOME ]]
if "$cli" isntall 2>err; then exit 1; fi
grep -q 'did you mean thorn install' err
[[ $("$cli" run hello -- echo --help) == --help ]]
[[ -z $("$cli" list) ]]
"$cli" plan hello --json | jq -e '.steps[0].action.name == "hello"' >/dev/null
for cmd in "info hello" "versions hello" "search hello" "build hello" "lock hello"; do
  $cli $cmd --json | jq -e . >/dev/null
done
"$cli" list --json | jq -e '. == []' >/dev/null
if "$cli" uninstall absent --json >out 2>/dev/null; then exit 1; fi
jq -e '.kind == "NotInstalled"' out >/dev/null
env -u THORN_REGISTRY "$cli" versions node | grep -Fx 22.14.0 >/dev/null
"$cli" run hello -- hello >out 2>err
[[ $(cat out) == hello ]]
if grep -q $'\033' out err; then exit 1; fi
# Warm runs stay quiet on stderr on pipes and terminals; -q and --quiet suppress builds.
"$cli" run hello -- hello >/dev/null 2>err
[[ ! -s err ]]
[[ $("$cli" run hello 2>err) == hello && ! -s err ]]
script -qec '"$THORN_TEST_CLI" run hello -- hello 2>"$tmp/tty.err"' /dev/null >"$tmp/tty.out"
[[ $(tr -d '\r' < "$tmp/tty.out") == hello && ! -s "$tmp/tty.err" ]]
script -qec '"$THORN_TEST_CLI" run hello -- hello' /dev/null >"$tmp/tty.all"
[[ $(tr -d '\r' < "$tmp/tty.all") == hello ]]
THORN_VERBOSE=1 "$cli" run hello -- hello >/dev/null 2>err
grep -q '^reuse hello' err
THORN_VERBOSE=1 script -qec '"$THORN_TEST_CLI" run hello -- hello 2>"$tmp/tty.verbose"' /dev/null >/dev/null
grep -q '^reuse hello' "$tmp/tty.verbose"
THORN_HOME=$tmp/quiet "$cli" run -q hello -- hello >out 2>err
[[ $(cat out) == hello && ! -s err ]]
THORN_HOME=$tmp/quiet2 "$cli" run --quiet hello -- hello >out 2>err
[[ $(cat out) == hello && ! -s err ]]
"$cli" help run | grep -Fq -- '--quiet'

# Without --, run starts the package's own command and passes every argument.
[[ $("$cli" run hello) == hello ]]
[[ $("$cli" run hello@1.0.0 --help) == hello ]]
# A file named like a package is still the package.
printf 'export default 1\n' >hello
[[ $("$cli" run hello) == hello ]]
rm hello

# Usage errors exit 2, failed builds 3; --platform is only for build-like commands.
status() { set +e; "$@" >/dev/null 2>&1; echo $?; set -e; }
[[ $(status "$cli" isntall) == 2 ]]
[[ $(status "$cli" run --platform linux-arm64 hello) == 2 ]]
[[ $(status "$cli" build --platform linux-armv7 hello) == 2 ]]
[[ $(status "$cli" run) == 2 ]]
echo 'export default thorn.build({ name: "bad", script: "exit 7" })' >bad.js
[[ $(status "$cli" build bad.js) == 3 ]]

# A command blocked by another holder of the store lock says why.
if command -v flock >/dev/null; then
  flock "$THORN_HOME/lock" sleep 2 &
  sleep 0.3
  "$cli" list 2>err >/dev/null
  wait
  grep -q "waiting for another Thorn process" err
fi

# Exercise the real TTY branch, including the no-color and explicit JSON modes.
script -qec '"$THORN_TEST_CLI" help build' /dev/null >help
grep -Fq $'\033[36m' help
NO_COLOR=1 script -qec '"$THORN_TEST_CLI" help build' /dev/null >plain
if grep -q $'\033' plain; then exit 1; fi
# Progress stays on stderr; stdout is only the result.
script -qec '"$THORN_TEST_CLI" plan hello --json 2>/dev/null' /dev/null | jq -e '.roots == [0]' >/dev/null
echo 'cli output passed'
