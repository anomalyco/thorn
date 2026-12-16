#!/usr/bin/env bash
# Integration check with the registry's official arm64 toolchains. The first
# two invocations may download archives; the source builds must work offline.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -sm) == 'Darwin arm64' ]] || { echo 'requires an Apple silicon Mac' >&2; exit 1; }
cli=$PWD/bin/thorn
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/macos-tools.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
cd "$tmp"
[[ $("$cli" run go -- go version) == *' darwin/arm64' ]]
[[ $("$cli" run node@22 -- node -p 'process.platform+"-"+process.arch') == darwin-arm64 ]]
export THORN_OFFLINE=1
cat > go.js <<'JS'
const go = thorn.import("go")
export default thorn.build({
  name: "gosource", tools: [go],
  script: `
    mkdir -p "$out/bin"
    printf '%s\\n' 'package main' 'func main() { println("go-source") }' > main.go
    CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=off go build -trimpath -o "$out/bin/gosource" main.go
  `,
})
JS
cat > node.js <<'JS'
const node = thorn.import("node@22")
export default thorn.build({
  name: "nodesource", tools: [node],
  script: `
    node -e 'require("node:fs").writeFileSync(process.env.out + "/version", process.platform+"-"+process.arch)'
  `,
})
JS
go_out=$("$cli" build go.js)
[[ $("$go_out/bin/gosource" 2>&1) == go-source ]]
node_out=$("$cli" build node.js)
[[ $(<"$node_out/version") == darwin-arm64 ]]
echo 'macOS toolchains passed'
