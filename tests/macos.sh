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
grep -q 'reuse probe' log
echo 'macOS arm64 passed'
