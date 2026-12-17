#!/usr/bin/env bash
# Nothing beside the executable, a project and an empty home. The test driver
# uses host utilities, but the CLI never sees them in PATH.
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
cp -r examples/hello-c "$tmp/project"
cd "$tmp"
run() { env -i HOME="$tmp" PATH=/empty "$tmp/thorn" "$@"; }
[[ $(run run hello -- hello) == 'Hello, world!' ]]
[[ $(run run node@25 -- node -p 'process.versions.node.split(".")[0]') == 25 ]]
cat > invalid.js <<'JS'
export default thorn.build({ name: "invalid", tools: ["cc"], script: "exit 0" })
JS
if run plan invalid.js 2>error; then exit 1; fi
grep -q 'tools must contain packages only' error
run lock project/package.js
jq -e '.packages["root:gcc"].bundle and ([.packages | to_entries[] | select(.key | test("^registry:[0-9a-f]{64}:libc$")) | .value.bundle] | length > 0)' project/thorn.lock >/dev/null
[[ $(run run project/package.js -- hello) == hello ]]
[[ $(env -i HOME="$tmp" THORN_OFFLINE=1 PATH=/empty ./thorn run project/package.js -- hello) == hello ]]
run install hello
[[ $("$tmp/.local/bin/hello") == 'Hello, world!' ]]
run uninstall hello
echo 'single binary passed'
