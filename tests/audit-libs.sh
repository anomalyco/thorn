#!/usr/bin/env bash
# Build outputs are audited for undeclared host userland libraries.
set -euo pipefail
cd "$(dirname "$0")/.."
cli=${THORN_BIN:-"$PWD/bin/thorn"}
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/audit-libs.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
source tests/lib.sh
export HOME=$tmp THORN_HOME=$tmp/home THORN_OFFLINE=1 THORN_CACHE=0
host=$(uname -sm)
if [[ $host == 'Linux x86_64' || $host == 'Linux aarch64' ]]; then
  if [[ $host == 'Linux aarch64' ]]; then
    multiarch=aarch64-linux-gnu; host_platform=linux-arm64
  else
    multiarch=x86_64-linux-gnu; host_platform=linux-amd64
  fi
  mkdir -p "$tmp/project"/{stub-src,libfoo-src,app-src,hostbad,hostgood-src}
  mkdir -p "$tmp/make"
  # A forged stub with no symbols, linked with unresolved symbols ignored.
  cc -shared -fPIC -Wl,-soname,libfakeuserland.so.1 -x c /dev/null -o "$tmp/make/libfakeuserland.so.1"
  cat > "$tmp/make/stub.c" <<'C'
int fakeuserland_symbol(void);
int main(void) { return fakeuserland_symbol(); }
C
  cc -o "$tmp/project/stub-src/app" "$tmp/make/stub.c" -L"$tmp/make" \
    -Wl,--no-as-needed -l:libfakeuserland.so.1 -Wl,--unresolved-symbols=ignore-all
  cat > "$tmp/project/stub.js" <<'JS'
export default thorn.build({
  name: "stub-app",
  source: "./stub-src",
  script: 'mkdir -p "$out/bin"; mv app "$out/bin/app"',
})
JS
  if "$cli" build "$tmp/project/stub.js" >"$tmp/stub.out" 2>"$tmp/stub.err"; then
    echo "forged host library was accepted" >&2
    exit 1
  fi
  grep -Fq "links host library 'libfakeuserland.so.1'" "$tmp/stub.err"

  # A library packaged in requires resolves the dependency.
  printf '%s\n' 'int foo(void) { return 42; }' > "$tmp/make/foo.c"
  cc -shared -fPIC -Wl,-soname,libfoo.so -o "$tmp/make/libfoo.so" "$tmp/make/foo.c"
  cat > "$tmp/make/main.c" <<'C'
int foo(void);
int main(void) { return foo() == 42 ? 0 : 1; }
C
  cc -o "$tmp/project/app-src/app" "$tmp/make/main.c" -L"$tmp/make" -lfoo
  mv "$tmp/make/libfoo.so" "$tmp/project/libfoo-src/libfoo.so"
  cat > "$tmp/project/libfoo.js" <<JS
export default thorn.build({
  name: "libfoo",
  source: "./libfoo-src",
  script: 'mkdir -p "\$out/lib/$multiarch"; mv libfoo.so "\$out/lib/$multiarch/libfoo.so"',
})
JS
  cat > "$tmp/project/app.js" <<'JS'
const libfoo = thorn.import("./libfoo.js")
export default thorn.build({
  name: "app",
  source: "./app-src",
  requires: [libfoo],
  script: 'mkdir -p "$out/bin"; mv app "$out/bin/app"',
})
JS
  out=$("$cli" build "$tmp/project/app.js")
  [[ -x "$out/bin/app" ]]

  # hostLibs only permits the hardware/display/audio driver allowlist.
  cat > "$tmp/project/hostbad.js" <<'JS'
export default thorn.build({
  name: "hostbad",
  hostLibs: ["libswscale.so.9"],
  script: 'mkdir -p "$out"; true',
})
JS
  if "$cli" plan "$tmp/project/hostbad.js" >"$tmp/bad.out" 2>"$tmp/bad.err"; then
    echo "unlisted host library was accepted" >&2
    exit 1
  fi
  grep -Fq "libswscale.so.9' is not a permitted host driver library" "$tmp/bad.err"

  # A permitted host driver SONAME passes the audit when declared.
  printf '%s\n' 'int vk_fake(void) { return 7; }' > "$tmp/make/vk.c"
  cc -shared -fPIC -Wl,-soname,libvulkan.so.1 -o "$tmp/make/libvulkan.so.1" "$tmp/make/vk.c"
  cat > "$tmp/make/vk-main.c" <<'C'
int vk_fake(void);
int main(void) { return vk_fake() == 7 ? 0 : 1; }
C
  cc -o "$tmp/project/hostgood-src/app" "$tmp/make/vk-main.c" -L"$tmp/make" -l:libvulkan.so.1
  cat > "$tmp/project/hostgood.js" <<'JS'
export default thorn.build({
  name: "hostgood",
  source: "./hostgood-src",
  hostLibs: ["libvulkan.so.1"],
  script: 'mkdir -p "$out/bin"; mv app "$out/bin/app"',
})
JS
  "$cli" plan "$tmp/project/hostgood.js" --json | jq -e '.steps[0].action.hostLibs == ["libvulkan.so.1"]' >/dev/null
  out=$("$cli" build "$tmp/project/hostgood.js")
  [[ -x "$out/bin/app" ]]
  cmp "$tmp/project/hostgood-src/app" "$out/bin/app"

  # A foreign host RPATH is stripped without otherwise rewriting the binary.
  mkdir -p "$tmp/project/rpath-src"
  printf '%s\n' 'int main(void) { return 0; }' > "$tmp/make/rpath.c"
  cc -o "$tmp/project/rpath-src/app" "$tmp/make/rpath.c" -Wl,-rpath,/opt/host-lib
  cat > "$tmp/project/rpath.js" <<'JS'
export default thorn.build({
  name: "rpath-app",
  source: "./rpath-src",
  script: 'mkdir -p "$out/bin"; mv app "$out/bin/app"',
})
JS
  out=$("$cli" build "$tmp/project/rpath.js")
  ! readelf -d "$out/bin/app" | grep -Fq /opt/host-lib

  # An ELF linking only OS-ABI libraries stays byte-identical even with a
  # non-libc requires package that ships a lib directory.
  mkdir -p "$tmp/project/osabi-src"
  cc -o "$tmp/project/osabi-src/app" "$tmp/make/rpath.c"
  osabi_sha=$(sha256sum "$tmp/project/osabi-src/app" | cut -d' ' -f1)
  cat > "$tmp/project/osabi.js" <<'JS'
const libfoo = thorn.import("./libfoo.js")
export default thorn.build({
  name: "osabi-app",
  source: "./osabi-src",
  requires: [libfoo],
  script: 'mkdir -p "$out/bin"; mv app "$out/bin/app"',
})
JS
  out=$("$cli" build "$tmp/project/osabi.js")
  [[ $(sha256sum "$out/bin/app" | cut -d' ' -f1) == "$osabi_sha" ]]
  cmp "$tmp/project/osabi-src/app" "$out/bin/app"

  # A package with only libc in requires that ships both a shared library and a
  # binary linking it (with a foreign RPATH) is wired with $ORIGIN and runs.
  mkdir -p "$tmp/project/selflib-src"
  cp "$tmp/project/libfoo-src/libfoo.so" "$tmp/project/selflib-src/libfoo.so"
  cc -o "$tmp/project/selflib-src/app" "$tmp/make/main.c" \
    -L"$tmp/project/selflib-src" -lfoo -Wl,-rpath,"/usr/lib/$multiarch"
  cat > "$tmp/project/fake-libc.js" <<JS
export default thorn.build({
  name: "fake-libc",
  script: 'mkdir -p "\$out/lib/$multiarch"; : > "\$out/lib/$multiarch/libc.so.6"',
})
JS
  cat > "$tmp/project/selflib.js" <<JS
const libc = thorn.import("./fake-libc.js")
export default thorn.build({
  name: "selflib-app",
  source: "./selflib-src",
  requires: [libc],
  script: 'mkdir -p "\$out/bin" "\$out/lib/$multiarch"; mv app "\$out/bin/app"; mv libfoo.so "\$out/lib/$multiarch/libfoo.so"',
})
JS
  out=$("$cli" build "$tmp/project/selflib.js")
  dyn=$(readelf -d "$out/bin/app")
  ! grep -Fq "/usr/lib/$multiarch" <<<"$dyn"
  ! grep -Fq fake-libc <<<"$dyn"
  grep -Fq "\$ORIGIN/../lib/$multiarch" <<<"$dyn"
  cmp "$tmp/project/selflib-src/libfoo.so" "$out/lib/$multiarch/libfoo.so"
  "$out/bin/app"

  # Cross-compiled outputs skip host ELF RPATH wiring and library auditing,
  # even when the target shares the host's ELF machine (e.g. android-arm64 on
  # linux-arm64).
  cat > "$tmp/project/cross-stub.js" <<JS
export default thorn.build({
  name: "cross-stub",
  runsOn: "$host_platform",
  source: "./stub-src",
  script: 'mkdir -p "\$out/bin"; mv app "\$out/bin/app"',
})
JS
  cross_out=$("$cli" build "$tmp/project/cross-stub.js" --platform android-arm64)
  cmp "$tmp/project/stub-src/app" "$cross_out/bin/app"
  echo 'Linux library audit passed'
elif [[ $host == 'Darwin arm64' ]]; then
  mkdir -p "$tmp/project"/{fake-src,escape-src,good-src,sys-src,rel-src}
  mkdir -p "$tmp/make"
  printf '%s\n' 'int fake(void) { return 1; }' > "$tmp/make/fake.c"
  cc -dynamiclib -install_name /usr/local/lib/libfake.dylib \
    -o "$tmp/make/libfake.dylib" "$tmp/make/fake.c"
  cat > "$tmp/make/fake-main.c" <<'C'
int fake(void);
int main(void) { return fake() == 1 ? 0 : 1; }
C
  cc -o "$tmp/project/fake-src/app" "$tmp/make/fake-main.c" -L"$tmp/make" -lfake
  cat > "$tmp/project/fake.js" <<'JS'
export default thorn.build({
  name: "fake-dylib",
  source: "./fake-src",
  script: 'mkdir -p "$out/bin"; mv app "$out/bin/app"',
})
JS
  if "$cli" build "$tmp/project/fake.js" >"$tmp/fake.out" 2>"$tmp/fake.err"; then
    echo "host dylib was accepted" >&2
    exit 1
  fi
  grep -Fq "links non-system dylib '/usr/local/lib/libfake.dylib'" "$tmp/fake.err"

  # Path traversal out of /usr/lib/ is still rejected.
  cc -dynamiclib -install_name /usr/lib/../local/lib/libfake.dylib \
    -o "$tmp/make/libescape.dylib" "$tmp/make/fake.c"
  cc -o "$tmp/project/escape-src/app" "$tmp/make/fake-main.c" -L"$tmp/make" -lescape
  cat > "$tmp/project/escape.js" <<'JS'
export default thorn.build({
  name: "escape-dylib",
  source: "./escape-src",
  script: 'mkdir -p "$out/bin"; mv app "$out/bin/app"',
})
JS
  if "$cli" build "$tmp/project/escape.js" >"$tmp/escape.out" 2>"$tmp/escape.err"; then
    echo "escaping /usr/lib dylib was accepted" >&2
    exit 1
  fi
  grep -Fq "links non-system dylib '/usr/lib/../local/lib/libfake.dylib'" "$tmp/escape.err"

  # Apple system libraries under /usr/lib/ (such as libicucore and libresolv) are allowed.
  printf '%s\n' 'int icu_stub(void) { return 1; }' > "$tmp/make/icu.c"
  printf '%s\n' 'int resolv_stub(void) { return 2; }' > "$tmp/make/resolv.c"
  cc -dynamiclib -install_name /usr/lib/libicucore.A.dylib \
    -o "$tmp/make/libicu_stub.dylib" "$tmp/make/icu.c"
  cc -dynamiclib -install_name /usr/lib/libresolv.9.dylib \
    -o "$tmp/make/libresolv_stub.dylib" "$tmp/make/resolv.c"
  cat > "$tmp/make/sys-main.c" <<'C'
int icu_stub(void);
int resolv_stub(void);
int main(void) { return icu_stub() + resolv_stub() == 3 ? 0 : 1; }
C
  cc -o "$tmp/project/sys-src/app" "$tmp/make/sys-main.c" -L"$tmp/make" -licu_stub -lresolv_stub
  cat > "$tmp/project/sys.js" <<'JS'
export default thorn.build({
  name: "sys-app",
  source: "./sys-src",
  script: 'mkdir -p "$out/bin"; mv app "$out/bin/app"',
})
JS
  out=$("$cli" build "$tmp/project/sys.js")
  [[ -x "$out/bin/app" ]]

  printf '%s\n' '#include <stdio.h>' 'int main(void) { puts("ok"); return 0; }' > "$tmp/make/good.c"
  cc -o "$tmp/project/good-src/app" "$tmp/make/good.c"
  cat > "$tmp/project/good.js" <<'JS'
export default thorn.build({
  name: "good-app",
  source: "./good-src",
  script: 'mkdir -p "$out/bin"; mv app "$out/bin/app"',
})
JS
  out=$("$cli" build "$tmp/project/good.js")
  [[ -x "$out/bin/app" ]]

  printf '%s\n' 'int foo(void) { return 42; }' > "$tmp/make/foo.c"
  cc -dynamiclib -install_name @loader_path/../lib/libfoo.dylib \
    -o "$tmp/make/libfoo.dylib" "$tmp/make/foo.c"
  cat > "$tmp/make/rel-main.c" <<'C'
int foo(void);
int main(void) { return foo() == 42 ? 0 : 1; }
C
  cc -o "$tmp/project/rel-src/app" "$tmp/make/rel-main.c" -L"$tmp/make" -lfoo
  mv "$tmp/make/libfoo.dylib" "$tmp/project/rel-src/libfoo.dylib"
  cat > "$tmp/project/rel.js" <<'JS'
export default thorn.build({
  name: "rel-app",
  source: "./rel-src",
  script: 'mkdir -p "$out/bin" "$out/lib"; mv app "$out/bin/app"; mv libfoo.dylib "$out/lib/libfoo.dylib"',
})
JS
  out=$("$cli" build "$tmp/project/rel.js")
  [[ -x "$out/bin/app" ]]
  echo 'macOS library audit passed'
else
  echo 'skip: library audit fixture requires Linux x86_64/aarch64 or Darwin arm64'
  exit 77
fi