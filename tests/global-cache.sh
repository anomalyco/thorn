#!/usr/bin/env bash
# Live Linux smoke test. Requires the public hello, jq and tree records, never a signing key.
set -euo pipefail
cd "$(dirname "$0")/.."
thorn=${THORN_BIN:-"$PWD/bin/thorn"}
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/global-cache.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
source tests/lib.sh
export THORN_VERBOSE=1
# The records are published per build key, so a recipe or engine change needs
# a republished cache. Stop at the first lookup instead of building to find out.
THORN_HOME="$tmp/probe" "$thorn" run hello -- hello >/dev/null 2>"$tmp/probe.log" &
probe=$!
while kill -0 "$probe" 2>/dev/null && ! grep -qE '^(restored|cache miss:) ' "$tmp/probe.log"; do sleep 0.2; done
kill -TERM "$probe" 2>/dev/null || true
wait "$probe" || true
if grep -m1 -E '^(restored|cache miss:) ' "$tmp/probe.log" | grep -q '^cache miss: .*HTTP 404'; then
  echo "skipped: the global cache has no records for this registry's build keys ($(grep -m1 '^cache miss:' "$tmp/probe.log" | cut -d: -f2 | tr -d ' ')); republish it first"
  exit 77
fi
run() {
  local store=$1 expected=$2
  shift 2
  [[ $(env THORN_HOME="$tmp/$store" "$@" "$thorn" run hello -- hello 2>"$tmp/log") == 'Hello, world!' ]]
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
mkdir -p "$tmp/registry"
cp -R ../thorn-packages/{*,.index} "$tmp/registry/"
sed -i 's/mkdir -p/true; mkdir -p/' "$tmp/registry/hello/default.js"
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
[[ $("$thorn" run tree -- tree --version 2>"$tmp/log") == tree* ]]
grep -q '^restored tree@' "$tmp/log"

# A transitive recipe change invalidates the lookup even with old hints.
cp ../thorn-packages/hello/default.js "$tmp/registry/hello/"
sed -i 's/sh build.sh/true; sh build.sh/' "$tmp/registry/make/default.js"
if THORN_REGISTRY="$tmp/registry" THORN_OFFLINE=1 "$thorn" run jq -- jq --version 2>"$tmp/log"; then exit 1; fi
grep -q 'offline: missing' "$tmp/log"
echo "global cache passed"
