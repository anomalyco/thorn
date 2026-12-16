#!/usr/bin/env bash
# Live Linux smoke test. Requires the public hello record, never a signing key.
set -euo pipefail
cd "$(dirname "$0")/.."
thorn=${THORN_BIN:-"$PWD/bin/thorn"}
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/global-cache.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
unset THORN_OFFLINE THORN_CACHE THORN_GITHUB_REPO THORN_REGISTRY
export THORN_VERBOSE=1
run() {
  local store=$1 expected=$2
  shift 2
  [[ $(env THORN_HOME="$tmp/$store" "$@" "$thorn" run hello -- hello 2>"$tmp/log") == hello ]]
  grep -q "^$expected hello" "$tmp/log" || { cat "$tmp/log" >&2; exit 1; }
}
run first restored
run first reuse THORN_OFFLINE=1
run offline build THORN_OFFLINE=1
if grep -q 'cache miss:' "$tmp/log"; then exit 1; fi
run disabled build THORN_CACHE=0
if grep -q 'cache miss:' "$tmp/log"; then exit 1; fi
run private build THORN_GITHUB_REPO=example/private
if grep -q 'cache miss:' "$tmp/log"; then exit 1; fi

# A changed action cannot use the published record. A 404 must fall back locally.
mkdir -p "$tmp/registry/hello"
cp ../thorn-packages/hello/{1.js,package.json} "$tmp/registry/hello/"
sed -i 's/mkdir -p/true; mkdir -p/' "$tmp/registry/hello/1.js"
run changed build THORN_REGISTRY="$tmp/registry"
grep -q 'cache miss: .*HTTP 404' "$tmp/log"
echo "global cache passed"
