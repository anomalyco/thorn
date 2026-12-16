#!/usr/bin/env bash
# Build in independent stores, then restore the closure without either producer.
set -euo pipefail
cd "$(dirname "$0")/.."
thorn=${THORN_BIN:-"$PWD/bin/thorn"}
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/relocation.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
export THORN_OFFLINE=1 HOME=$tmp
unset THORN_REGISTRY
mkdir -p "$tmp/project/src"
echo portable > "$tmp/project/src/data"
cat > "$tmp/project/package.js" <<'JS'
const dep = thorn.build({
  name: "dep", source: "./src", outputs: ["out", "dev"],
  script: `
    echo "$out" > "$out/root"
    cp data "$out/data"
    ln -s "$out/data" "$dev/link"
    mkdir "$out/bin"
    printf '#!/bin/sh\\ncat "%s/data"\\n' "$out" > "$out/bin/read-data"
    chmod +x "$out/bin/read-data"
  `,
})
export default thorn.build({
  name: "consumer", tools: [dep], env: { ROOT: dep.path(), LINK: dep.dev.path("link") },
  script: `
    test -z "$THORN_HOME"
    test ! -e /etc/os-release
    test "$HOME" = /home/build
    test "$TMPDIR" = /tmp
    test "$(cat "$ROOT/root")" = "$ROOT"
    test "$(read-data)" = "$(cat "$LINK")"
    mkdir "$out/bin"
    printf '#!/bin/sh\\ncat "%s/value" "%s/data"\\n' "$out" "$ROOT" > "$out/bin/show"
    chmod +x "$out/bin/show"
    echo local > "$out/value"
    printf '%65532s%s' '' "$ROOT" > "$out/boundary"
    ln -s "$LINK" "$out/link"
  `,
})
JS
entry=$tmp/project/package.js
cache=$tmp/cache
export THORN_HOME=$tmp/a
first=$("$thorn" build "$entry")
pin=$("$thorn" pack "$cache" "$entry")
[[ $("$first/bin/show") == $'local\nportable' ]]
if grep -F "$tmp" "$cache/$pin.json"; then exit 1; fi
cp -R "$tmp/project" "$tmp/other"
entry=$tmp/other/package.js
export THORN_HOME=$tmp/independent
second=$("$thorn" build "$entry")
[[ ${first#*/store/} == "${second#*/store/}" ]]
[[ $("$thorn" pack "$cache" "$entry") == "$pin" ]]
mv "$tmp/a" "$tmp/gone"
mv "$THORN_HOME" "$tmp/also-gone"
export THORN_HOME=$tmp/new/longer/store-root
"$thorn" restore "$cache" "$pin"
third=$("$thorn" build "$entry" 2>"$tmp/log")
[[ $third == "$THORN_HOME/store/${first#*/store/}" ]]
[[ $(grep -c '^reuse ' "$tmp/log") == 2 ]]
[[ $(cat "$third/link") == portable ]]
[[ $(cat "$third/boundary") == *"$THORN_HOME/store/"*-dep/files/out ]]
[[ $("$thorn" run "$entry" -- show) == $'local\nportable' ]]
[[ $("$thorn" pack "$cache" "$entry") == "$pin" ]]
echo changed > "$tmp/other/src/data"
changed=$("$thorn" build "$entry")
[[ $third != "$changed" && $(cat "$changed/link") == changed ]]

# Copying an already-materialized store must not reuse stale runtime paths.
echo portable > "$tmp/other/src/data"
if THORN_HOME=$tmp/gone "$thorn" build "$entry" 2>"$tmp/error"; then exit 1; fi
grep -q 'runtime cache verification failed' "$tmp/error"
chmod u+w "$third/bin/show"
echo broken >> "$third/bin/show"
if "$thorn" restore "$cache" "$pin" 2>"$tmp/error"; then exit 1; fi
grep -q 'runtime cache verification failed' "$tmp/error"

# Refuse a broken closure even with a freshly recomputed index digest.
jq 'del(.records[0])' "$cache/$pin.json" > "$tmp/incomplete"
bad=$(sha256sum "$tmp/incomplete" | cut -d' ' -f1)
mv "$tmp/incomplete" "$cache/$bad.json"
if THORN_HOME=$tmp/empty "$thorn" restore "$cache" "$bad" 2>"$tmp/error"; then exit 1; fi
grep -q 'missing or mismatched dependency' "$tmp/error"

cat > "$tmp/binary.js" <<'JS'
export default thorn.build({name:"binary",script:'printf "prefix\\000%s" "$out" > "$out/bin"'})
JS
if "$thorn" build "$tmp/binary.js" 2>"$tmp/error"; then exit 1; fi
grep -q 'non-relocatable binary store reference' "$tmp/error"
[[ -z $(find "$THORN_HOME/store" -name '*-binary') ]]
echo 'offline relocation passed'
