#!/usr/bin/env bash
# Linux builds wire exact, demand-driven ELF DT_RPATH entries for sibling
# libraries in $out and declared requires inputs in the store.
set -euo pipefail
cd "$(dirname "$0")/.."
case $(uname -sm) in
  'Linux x86_64') multiarch=x86_64-linux-gnu ;;
  'Linux aarch64') multiarch=aarch64-linux-gnu ;;
  *) echo 'skip: store rpath fixture requires Linux x64 or arm64'; exit 77 ;;
esac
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
cat > project/libfoo.js <<JS
export default thorn.build({
  name: "libfoo",
  source: "./libfoo",
  script: \`
    mkdir -p "\$out/lib/$multiarch"
    mv libfoo.so "\$out/lib/$multiarch/libfoo.so"
  \`,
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
grep -Fq -- "-libfoo/files/out/lib/$multiarch" <<<"$dynamic"
! grep -Fq '$ORIGIN' <<<"$dynamic"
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
grep -Fq -- "-libfoo/files/out/lib/$multiarch" <<<"$dynamic2"
! grep -Fq "$tmp/a" <<<"$dynamic2"

# 1-3. Self-contained package (no external requires): multiarch sibling,
# versioned symlink, sibling .so, and deeply nested plugin + binary.
mkdir -p make project/self-src
printf '%s\n' 'int self_val(void) { return 7; }' > make/self.c
printf '%s\n' 'int b_val(void) { return 11; }' > make/b.c
printf '%s\n' 'int b_val(void); int a_val(void) { return b_val() + 1; }' > make/a.c
printf '%s\n' 'int b_val(void); int p_val(void) { return b_val() + 2; }' > make/p.c
printf '%s\n' 'int pq_val(void) { return 17; }' > make/pq.c
cat > make/tool.c <<'C'
#include <stdio.h>
int self_val(void);
int main(void) { printf("self=%d\n", self_val()); return self_val() == 7 ? 0 : 1; }
C
cat > make/iso.c <<'C'
#include <stdio.h>
int pq_val(void);
int main(void) { printf("pq=%d\n", pq_val()); return pq_val() == 17 ? 0 : 1; }
C
cc -shared -fPIC -Wl,-soname,libself.so.1 -o project/self-src/libself.so.1.0.0 make/self.c
ln -s libself.so.1.0.0 project/self-src/libself.so.1
cc -o project/self-src/tool make/tool.c -Lproject/self-src -l:libself.so.1
cc -shared -fPIC -Wl,-soname,libb.so.1 -o project/self-src/libb.so.1 make/b.c
cc -shared -fPIC -Wl,-soname,liba.so.1 -o project/self-src/liba.so.1 make/a.c -Lproject/self-src -l:libb.so.1
cc -shared -fPIC -o project/self-src/p.so make/p.c -Lproject/self-src -l:libb.so.1
cc -shared -fPIC -Wl,-soname,libpq.so.5 -o project/self-src/libpq.so.5 make/pq.c
cc -o project/self-src/isolationtester make/iso.c -Lproject/self-src -l:libpq.so.5
# Remove the symlink from source and recreate it inside the build script.
rm project/self-src/libself.so.1
cat > project/self.js <<JS
export default thorn.build({
  name: "self",
  source: "./self-src",
  script: \`
    mkdir -p "\$out/bin" "\$out/lib/$multiarch/plugins/sub" "\$out/lib/pgxs/src/test/isolation"
    mv libself.so.1.0.0 "\$out/lib/$multiarch/"
    ln -s libself.so.1.0.0 "\$out/lib/$multiarch/libself.so.1"
    mv tool "\$out/bin/tool"
    mv libb.so.1 liba.so.1 "\$out/lib/$multiarch/"
    mv p.so "\$out/lib/$multiarch/plugins/sub/p.so"
    mv libpq.so.5 "\$out/lib/libpq.so.5"
    mv isolationtester "\$out/lib/pgxs/src/test/isolation/tool"
  \`,
})
JS
self_out=$("$cli" build "$tmp/project/self.js")
[[ $("$self_out/bin/tool") == self=7 ]]
[[ $("$self_out/lib/pgxs/src/test/isolation/tool") == pq=17 ]]
readelf -d "$self_out/bin/tool" | grep -Fq "Library rpath: [\$ORIGIN/../lib/$multiarch]"
readelf -d "$self_out/lib/$multiarch/liba.so.1" | grep -Fq 'Library rpath: [$ORIGIN]'
! readelf -d "$self_out/lib/$multiarch/libb.so.1" | grep -Eq '\((RPATH|RUNPATH)\)'
readelf -d "$self_out/lib/$multiarch/plugins/sub/p.so" | grep -Fq 'Library rpath: [$ORIGIN/../..]'
readelf -d "$self_out/lib/pgxs/src/test/isolation/tool" | grep -Fq 'Library rpath: [$ORIGIN/../../../..]'

# 4. Byte-for-byte preservation when a binary only links libc, even with unused requires.
mkdir -p project/plain-src
printf '%s\n' '#include <stdio.h>' 'int main(void) { puts("plain"); return 0; }' > make/plain.c
cc -o project/plain-src/plain make/plain.c
cat > project/plain.js <<'JS'
const libfoo = thorn.import("./libfoo.js")
export default thorn.build({
  name: "plain",
  source: "./plain-src",
  requires: [libfoo],
  script: `
    mkdir -p "$out/bin"
    mv plain "$out/bin/plain"
    sha256sum "$out/bin/plain" | cut -d' ' -f1 > "$out/plain.sha256"
  `,
})
JS
plain_out=$("$cli" build "$tmp/project/plain.js")
[[ $("$plain_out/bin/plain") == plain ]]
[[ $(sha256sum "$plain_out/bin/plain" | cut -d' ' -f1) == $(<"$plain_out/plain.sha256") ]]
! readelf -d "$plain_out/bin/plain" | grep -Eq '\((RPATH|RUNPATH)\)'

# 5. Foreign RPATH/RUNPATH is stripped (no empty DT_RPATH left behind),
# DT_RUNPATH is converted to DT_RPATH, and testdata fixtures stay untouched.
mkdir -p project/strip-src
cc -o project/strip-src/foreign make/plain.c -Wl,--disable-new-dtags,-rpath,/usr/local/lib
cc -o project/strip-src/foreign-runpath make/plain.c -Wl,--enable-new-dtags,-rpath,/usr/local/lib
cc -o project/strip-src/keep-runpath make/plain.c -Wl,--enable-new-dtags,-rpath,'$ORIGIN/../lib'
cc -o project/strip-src/mixed-runpath make/plain.c -Wl,--enable-new-dtags,-rpath,'/usr/local/lib:$ORIGIN/../lib'
cp project/strip-src/foreign project/strip-src/fixture
cat > project/strip.js <<'JS'
export default thorn.build({
  name: "strip",
  source: "./strip-src",
  script: `
    mkdir -p "$out/bin" "$out/testdata"
    mv foreign foreign-runpath keep-runpath mixed-runpath "$out/bin/"
    mv fixture "$out/testdata/fixture"
    sha256sum "$out/testdata/fixture" | cut -d' ' -f1 > "$out/fixture.sha256"
  `,
})
JS
strip_out=$("$cli" build "$tmp/project/strip.js")
! readelf -d "$strip_out/bin/foreign" | grep -Eq '\((RPATH|RUNPATH)\)'
! readelf -d "$strip_out/bin/foreign-runpath" | grep -Eq '\((RPATH|RUNPATH)\)'
readelf -d "$strip_out/bin/keep-runpath" | grep -Fq 'Library rpath: [$ORIGIN/../lib]'
! readelf -d "$strip_out/bin/keep-runpath" | grep -Fq '(RUNPATH)'
readelf -d "$strip_out/bin/mixed-runpath" | grep -Fq 'Library rpath: [$ORIGIN/../lib]'
! readelf -d "$strip_out/bin/mixed-runpath" | grep -Fq '(RUNPATH)'
! readelf -d "$strip_out/bin/mixed-runpath" | grep -Fq '/usr/local/lib'
[[ $("$strip_out/bin/foreign") == plain ]]
[[ $("$strip_out/bin/keep-runpath") == plain ]]
[[ $("$strip_out/bin/mixed-runpath") == plain ]]
[[ $(sha256sum "$strip_out/testdata/fixture" | cut -d' ' -f1) == $(<"$strip_out/fixture.sha256") ]]

echo 'store rpath passed'
