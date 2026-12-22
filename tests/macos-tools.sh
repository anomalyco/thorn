#!/usr/bin/env bash
# Integration check with the registry's official arm64 toolchains. The first
# invocations may download archives; the build fixtures must work offline.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -sm) == 'Darwin arm64' ]] || { echo 'requires an Apple silicon Mac' >&2; exit 1; }
cli=$PWD/bin/thorn
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/macos-tools.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
cd "$tmp"
[[ $("$cli" run go-bin@1.27.5 -- go version) == *' darwin/arm64' ]]
[[ $("$cli" run bun-bin@1.4.5 -- bun --version) == 1.4.5 ]]
"$cli" run make -- make --version >/dev/null
export THORN_OFFLINE=1
cat > make.js <<'JS'
const make = thorn.import("make")
export default thorn.build({
  name: "maketool", tools: [make],
  script: 'make --version | head -1 > "$out/version"',
})
JS
cat > bun.js <<'JS'
const bun = thorn.import("bun-bin@1.4.5")
export default thorn.build({
  name: "buntool", tools: [bun],
  script: 'bun -e \'console.log(process.platform+"-"+process.arch)\' > "$out/version"',
})
JS
make_out=$("$cli" build make.js)
grep -q 'GNU Make' "$make_out/version"
bun_out=$("$cli" build bun.js)
[[ $(<"$bun_out/version") == darwin-arm64 ]]
echo 'macOS toolchains passed'
