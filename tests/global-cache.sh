#!/usr/bin/env bash
# Live Linux smoke test. Requires the public hello, jq and jq-bin records, never a signing key.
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
# A signed program can be installed and kept offline without its build tools.
export HOME=$tmp/user THORN_HOME=$tmp/direct
mkdir -p "$HOME"
"$thorn" install jq >"$tmp/out" 2>"$tmp/log"
grep -q '^restored jq@' "$tmp/log"
[[ -z $(ls -A "$THORN_HOME/sources") ]]
[[ $(ls "$THORN_HOME/store" | wc -l) == 1 ]]
[[ $("$HOME/.local/bin/jq" -n '6 * 7') == 42 ]]
THORN_OFFLINE=1 "$thorn" gc --apply
[[ $(THORN_OFFLINE=1 "$thorn" run jq -- jq -n '6 * 7' 2>"$tmp/log") == 42 ]]

# A container-signed artifact must be trusted by the shipped CLI too.
[[ $("$thorn" run jq-bin -- jq -n '6 * 7' 2>"$tmp/log") == 42 ]]
grep -q '^restored jq-bin@' "$tmp/log"

# A transitive recipe change invalidates the lookup even with old hints.
cp -R ../thorn-packages/{jq,jq-bin,make,gcc-bootstrap,coreutils-bin,libc,cxxruntime,cache.json,.index} "$tmp/registry/"
sed -i 's/sh build.sh/true; sh build.sh/' "$tmp/registry/make/default.js"
if THORN_REGISTRY="$tmp/registry" THORN_OFFLINE=1 "$thorn" run jq -- jq --version 2>"$tmp/log"; then exit 1; fi
grep -q 'offline: missing' "$tmp/log"
echo "global cache passed"
