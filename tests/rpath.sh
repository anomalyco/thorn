#!/usr/bin/env bash
# Linux builds wire ELF DT_RPATH entries to the store libraries of their requires.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -sm) == "Linux x86_64" ]] || { echo 'skip: store rpath fixture requires Linux x64'; exit 77; }
cli=${THORN_BIN:-"$PWD/bin/thorn"}
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/rpath.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
source tests/lib.sh
cd "$tmp"
mkdir -p project/libfoo project/app
cat > project/foo.c <<'C'
int foo(void) { return 42; }
C
cat > project/main.c <<'C'
#include <stdio.h>
int foo(void);
int main(void) { printf("foo=%d\n", foo()); return foo() == 42 ? 0 : 1; }
C
cc -shared -fPIC -Wl,-soname,libfoo.so -o project/libfoo/libfoo.so project/foo.c
cc -o project/app/app project/main.c -Lproject/libfoo -lfoo
cat > project/libfoo.js <<'JS'
export default thorn.build({
  name: "libfoo",
  source: "./libfoo",
  script: `
    mkdir -p "$out/lib/x86_64-linux-gnu"
    mv libfoo.so "$out/lib/x86_64-linux-gnu/libfoo.so"
  `,
})
JS
cat > project/app.js <<'JS'
const libfoo = thorn.import("./libfoo.js")
export default thorn.build({
  name: "app",
  source: "./app",
  requires: [libfoo],
  script: `
    mkdir -p "$out/bin"
    mv app "$out/bin/app"
  `,
})
JS
export HOME=$tmp/home THORN_HOME=$tmp/a THORN_OFFLINE=1
out=$("$cli" build "$tmp/project/app.js")
[[ $("$out/bin/app") == foo=42 ]]
dynamic=$(readelf -d "$out/bin/app")
grep -Fq '(RPATH)' <<<"$dynamic"
grep -Fq -- '-libfoo/files/out/lib/x86_64-linux-gnu' <<<"$dynamic"
grep -Fq '$ORIGIN/../lib' <<<"$dynamic"
! grep -Fq '(RUNPATH)' <<<"$dynamic"
! grep -Fq 'lib/runtime' <<<"$dynamic"

pin=$("$cli" pack "$tmp/cache" "$tmp/project/app.js")
mv "$tmp/a" "$tmp/gone"
export THORN_HOME=$tmp/b
"$cli" restore "$tmp/cache" "$pin" >/dev/null
out2=$("$cli" build "$tmp/project/app.js" 2>"$tmp/log")
[[ $out2 != "$out" ]]
[[ $("$out2/bin/app") == foo=42 ]]
grep -Fq 'reuse app' "$tmp/log"
dynamic2=$(readelf -d "$out2/bin/app")
grep -Fq -- '-libfoo/files/out/lib/x86_64-linux-gnu' <<<"$dynamic2"
! grep -Fq "$tmp/a" <<<"$dynamic2"
echo 'store rpath passed'
