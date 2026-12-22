#!/usr/bin/env bash
# Nothing beside the executable, a local registry, a project and an empty home.
# The test driver uses host utilities, but the CLI never sees them in PATH.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/portable.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
if readelf -l bin/thorn | grep -q INTERP || readelf -d bin/thorn | grep -q NEEDED; then
  echo 'unexpected dynamic dependency' >&2
  exit 1
fi
cp bin/thorn "$tmp/"
# The fixture uses the bootstrap compiler seed so a routine test doesn't build
# GCC from source.
cp -r examples/hello-c "$tmp/project"
sed -i 's/thorn.import("gcc")/thorn.import("gcc-bootstrap")/' "$tmp/project/package.js"
# A registry fixture keeps named package runs and installs off the gcc toolchain.
mkdir -p "$tmp/registry/hello" "$tmp/registry/.index"
cat > "$tmp/registry/hello/default.js" <<'JS'
export default thorn.build({
  name: "hello",
  version: "1.0.0",
  script: `
    mkdir -p "$out/bin"
    echo '#!/bin/sh' > "$out/bin/hello"
    echo 'echo Hello, world!' >> "$out/bin/hello"
    chmod +x "$out/bin/hello"
  `,
})
JS
echo '{"description":"Offline test package","homepage":"https://github.com/anomalyco/thorn","build":"source","license":"MIT"}' > "$tmp/registry/hello/package.json"
echo '{"versions":["1.0.0"],"fixed":true}' > "$tmp/registry/.index/hello.json"
cd "$tmp"
run() { env -i HOME="$tmp" PATH=/empty "$tmp/thorn" "$@"; }
registry_run() { env -i HOME="$tmp" PATH=/empty THORN_REGISTRY="$tmp/registry" THORN_OFFLINE=1 "$tmp/thorn" "$@"; }
[[ $(registry_run run hello -- hello) == 'Hello, world!' ]]
cat > invalid.js <<'JS'
export default thorn.build({ name: "invalid", tools: ["cc"], script: "exit 0" })
JS
if run plan invalid.js 2>error; then exit 1; fi
grep -q 'tools must contain packages only' error
run lock project/package.js
jq -e '.packages["root:gcc-bootstrap"].bundle and ([.packages | to_entries[] | select(.key | test("^registry:[0-9a-f]{64}:libc$")) | .value.bundle] | length > 0)' project/thorn.lock >/dev/null
[[ $(run run project/package.js -- hello) == hello ]]
[[ $(env -i HOME="$tmp" THORN_OFFLINE=1 PATH=/empty ./thorn run project/package.js -- hello) == hello ]]
registry_run install hello
[[ $("$tmp/.local/bin/hello") == 'Hello, world!' ]]
registry_run uninstall hello
echo 'single binary passed'
