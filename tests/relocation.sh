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
# Give the sandbox a real ELF with room for its output path. No toolchain
# download or compiler mount is needed, and the consumer runs it on the host.
cc -x c -o "$tmp/project/src/probe" - <<'C'
#include <stdio.h>
static char path[512] = "THORN_PROBE_FILENAME";
int main(void) {
    FILE *fp = fopen(path, "r");
    if (!fp) return 1;
    int ch;
    while ((ch = fgetc(fp)) != EOF) putchar(ch);
    return fclose(fp);
}
C
LC_ALL=C grep -abo THORN_PROBE_FILENAME "$tmp/project/src/probe" | cut -d: -f1 > "$tmp/project/src/offset"
cat > "$tmp/project/package.js" <<'JS'
const dep = thorn.build({
  name: "dep", source: "./src", outputs: ["out", "dev"],
  script: `
    echo "$out" > "$out/root"
    cp data "$out/data"
    ln -s "$out/data" "$dev/link"
    mkdir "$out/bin"
    cp probe "$out/bin/probe"
    printf '%s/data\\000' "$out" | dd of="$out/bin/probe" bs=1 seek="$(cat offset)" conv=notrunc
    printf '#!%s/bin/probe\\n' "$out" > "$out/bin/via-shebang"
    chmod +x "$out/bin/via-shebang"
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
    ln -s "$ROOT/bin/via-shebang" "$out/bin/check-elf"
  `,
})
JS
entry=$tmp/project/package.js
cache=$tmp/cache
export THORN_HOME=$tmp/a
first=$("$thorn" build "$entry")
pin=$("$thorn" pack "$cache" "$entry")
[[ $("$first/bin/show") == $'local\nportable' ]]
[[ $("$first/bin/check-elf") == portable ]]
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
[[ $("$third/bin/check-elf") == portable ]]
# Reject an oversized prefix rather than truncating a filename or changing
# ELF offsets. No partial output may be published.
long=$tmp/$(printf '%0150d' 0)
if THORN_HOME=$long "$thorn" restore "$cache" "$pin" 2>"$tmp/error"; then exit 1; fi
grep -q 'store path too long for binary relocation' "$tmp/error"
[[ -z $(ls -A "$long/store") ]]
echo changed > "$tmp/other/src/data"
changed=$("$thorn" build "$entry")
[[ $third != "$changed" && $(cat "$changed/link") == changed ]]

# Copying an already-materialized store must not reuse stale runtime paths.
# Such records and damaged ones are rebuilt or restored again instead.
echo portable > "$tmp/other/src/data"
moved=$(THORN_HOME=$tmp/gone "$thorn" build "$entry" 2>"$tmp/error")
grep -q 'rebuilding: runtime cache verification failed' "$tmp/error"
[[ $("$moved/bin/show") == $'local\nportable' ]]
chmod u+w "$third/bin/show"
echo broken >> "$third/bin/show"
"$thorn" restore "$cache" "$pin" 2>"$tmp/error"
grep -q 'replacing: runtime cache verification failed' "$tmp/error"
if grep -q broken "$third/bin/show"; then exit 1; fi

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
