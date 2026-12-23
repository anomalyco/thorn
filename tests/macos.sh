#!/usr/bin/env bash
# Exercise a copied executable with an empty home and no external PATH.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -sm) == 'Darwin arm64' ]] || { echo 'requires an Apple silicon Mac' >&2; exit 1; }
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/macos.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
cp bin/thorn "$tmp/"
cd "$tmp"
lipo thorn -verify_arch arm64
otool -L thorn > dependencies
if tail -n +2 dependencies | grep -Ev '^[[:space:]]+(/usr/lib/|/System/Library/)'; then
  echo 'unexpected non-system dependency' >&2
  exit 1
fi
mkdir home
run() { env -i HOME="$PWD/home" THORN_HOME="$store" PATH=/empty THORN_OFFLINE=1 "$PWD/thorn" "$@"; }
store=$PWD/data
run --version
run versions node > versions
test -s versions
cat > thorn.js <<'JS'
export default thorn.build({
  name: "probe",
  env: { TARGET: thorn.platform },
  script: `
    test "$(uname -m)" = arm64
    test ! -r /etc/passwd
    test ! -x /usr/bin/curl
    mkdir -p "$out/bin"
    printf '#!/bin/sh\\necho %s\\n' "$TARGET" > "$out/bin/probe"
    chmod +x "$out/bin/probe"
  `,
})
JS
[[ $(run run thorn.js -- probe) == darwin-arm64 ]]
index=$(run pack cache thorn.js)
store=$PWD/restored
run restore cache "$index"
[[ $(run run thorn.js -- probe 2>log) == darwin-arm64 ]]
[[ ! -s log ]]
script -q /dev/null sh -c 'exec env -i HOME="$1/home" THORN_HOME="$2" PATH=/empty THORN_OFFLINE=1 "$1/thorn" run thorn.js -- probe 2>"$1/tty.err"' sh "$PWD" "$store" >"$tmp/tty.out"
tty=$(tr -d '\r\b' < "$tmp/tty.out")
[[ ${tty#^D} == darwin-arm64 && ! -s "$tmp/tty.err" ]]

# A named registry launch uses the revision-keyed launch cache when warm.
mkdir -p "$tmp/registry/probe" "$tmp/registry/.index"
cp thorn.js "$tmp/registry/probe/default.js"
echo '{"versions":["1.0.0"]}' >"$tmp/registry/.index/probe.json"
printf '0123456789abcdef0123456789abcdef01234567\n' >"$tmp/registry/.revision"
regrun() { env -i HOME="$PWD/home" THORN_HOME="$store" PATH=/empty THORN_OFFLINE=1 THORN_REGISTRY="$tmp/registry" "$PWD/thorn" "$@"; }
[[ $(regrun run probe -- probe) == darwin-arm64 ]]
[[ $(find "$store/launch" -name '*.json' | wc -l | tr -d ' ') == 1 ]]
[[ $(regrun run probe -- probe 2>reg.log) == darwin-arm64 && ! -s reg.log ]]

# A script step gets Apple's Command Line Tools offline: C, C++, ar and make.
mkdir native
printf '%s\n' 'int answer(void) { return 42; }' > native/answer.c
printf '%s\n' '#include <iostream>' 'extern "C" int answer(void);' \
  'int main() { std::cout << "native " << answer() << std::endl; }' > native/main.cc
printf '%s\n' 'app: main.cc libanswer.a' > native/Makefile
printf '\t%s\n' '$(CXX) -O2 main.cc libanswer.a -o app' >> native/Makefile
printf '%s\n' 'libanswer.a: answer.c' >> native/Makefile
printf '\t%s\n' '$(CC) -O2 -c answer.c' '$(AR) rc libanswer.a answer.o' >> native/Makefile
cat > native.js <<'JS'
export default thorn.build({
  name: "native",
  source: "./native",
  script: `
    test "$(command -v clang)" = /Library/Developer/CommandLineTools/usr/bin/clang
    test -d "$SDKROOT/usr/include"
    cc -dM -E -x c /dev/null | grep -q __aarch64__
    test "$(xcrun --show-sdk-path)" = "$SDKROOT"
    make
    mkdir -p "$out/bin"
    cp app "$out/bin/native"
  `,
})
JS
[[ $(run run native.js -- native) == 'native 42' ]]
echo 'macOS arm64 passed'
