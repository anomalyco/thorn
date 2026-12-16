#!/usr/bin/env bash
# Help must work without a store, and child arguments must not be eaten by Thorn.
set -euo pipefail
cd "$(dirname "$0")/.."
cli=$PWD/bin/thorn
tmp=$(mktemp -d "$PWD/.cache/output.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
export HOME=$tmp THORN_HOME=$tmp/data THORN_OFFLINE=1 TERM=xterm-256color
unset NO_COLOR THORN_REGISTRY THORN_VERBOSE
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
"$cli" plan hello | jq -e '.steps[0].action.name == "hello"' >/dev/null
"$cli" versions node | grep -Fx 22.14.0 >/dev/null
"$cli" run hello -- hello >out 2>err
[[ $(cat out) == hello ]]
if grep -q $'\033' out err; then exit 1; fi

# Exercise the real TTY branch, including the no-color and explicit JSON modes.
export THORN_TEST_CLI=$cli
script -qec '"$THORN_TEST_CLI" help build' /dev/null >help
grep -Fq $'\033[36m' help
NO_COLOR=1 script -qec '"$THORN_TEST_CLI" help build' /dev/null >plain
if grep -q $'\033' plain; then exit 1; fi
script -qec '"$THORN_TEST_CLI" plan hello --json' /dev/null | jq -e '.roots == [0]' >/dev/null
echo 'cli output passed'
