#!/usr/bin/env bash
# A build step's requires are merged into a read-only $deps prefix on both platforms.
set -euo pipefail
cd "$(dirname "$0")/.."
cli=${THORN_BIN:-"$PWD/bin/thorn"}
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/deps.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
source tests/lib.sh
export THORN_HOME=$tmp/home THORN_OFFLINE=1
mkdir -p "$tmp/project"
cat > "$tmp/project/package.js" <<'JS'
const mac = thorn.platform === "darwin-arm64"
const libdir = mac ? "lib" : (thorn.platform === "linux-arm64" ? "lib/aarch64-linux-gnu" : "lib/x86_64-linux-gnu")
const base = thorn.build({
  name: "base",
  version: "1.0.0",
  script: `
    mkdir -p "$out/include" "$out/share/base"
    printf '#define BASE 1\\n' > "$out/include/base.h"
    printf 'base\\n' > "$out/share/base/data"
  `,
})
const foo = thorn.build({
  name: "foo",
  version: "1.0.0",
  requires: [base],
  script: `
    mkdir -p "$out/include" "$out/${libdir}/pkgconfig" "$out/share/foo" "$out/bin" "$out/lib64"
    printf 'loader\\n' > "$out/${libdir}/loader"
    ln -s /${libdir}/loader "$out/lib64/loader"
    printf '#define FOO 42\\n' > "$out/include/foo.h"
    printf 'libfoo\\n' > "$out/${libdir}/libfoo.a"
    printf 'Name: foo\\nVersion: 1.0.0\\n' > "$out/${libdir}/pkgconfig/foo.pc"
    printf 'foo-data\\n' > "$out/share/foo/data.txt"
    printf '#!/bin/sh\\necho foo\\n' > "$out/bin/foo-config"
    chmod +x "$out/bin/foo-config"
  `,
})
export default thorn.build({
  name: "consumer",
  version: "1.0.0",
  requires: [foo],
  script: `
    test -f "$deps/include/base.h"
    test -f "$deps/include/foo.h"
    test "$(cat "$deps/share/base/data")" = base
    test "$(cat "$deps/share/foo/data.txt")" = foo-data
    test -f "$deps/lib/libfoo.a"
    test -f "$deps/lib/pkgconfig/foo.pc"
    test -f "$deps/lib/loader"
    test -x "$deps/bin/foo-config"
    for name in CPATH LIBRARY_PATH CPPFLAGS LDFLAGS PKG_CONFIG_PATH CMAKE_PREFIX_PATH; do
      if env | grep -q "^$name="; then
        echo "$name was set implicitly" >&2
        exit 1
      fi
    done
    if (echo nope > "$deps/write-test") 2>/dev/null; then
      echo "deps prefix is writable" >&2
      exit 1
    fi
    cat > configure <<'SH'
#!/bin/sh
prefix=$(printf '%s' "$1" | sed 's/^--with-foo=//')
test -f "$prefix/include/foo.h"
test -f "$prefix/lib/libfoo.a"
SH
    chmod +x configure
    ./configure --with-foo="$deps"
    cat > compile.sh <<'SH'
#!/bin/sh
inc=
lib=
for arg in "$@"; do
  case $arg in
    -I*) inc=$(printf '%s' "$arg" | sed 's/^-I//') ;;
    -L*) lib=$(printf '%s' "$arg" | sed 's/^-L//') ;;
  esac
done
test -f "$inc/foo.h"
test -f "$lib/libfoo.a"
SH
    chmod +x compile.sh
    ./compile.sh -I"$deps/include" -L"$deps/lib"
    echo ok > "$out/result"
  `,
})
JS
out=$("$cli" build "$tmp/project/package.js")
[[ $(cat "$out/result") == ok ]]
echo 'deps prefix passed'