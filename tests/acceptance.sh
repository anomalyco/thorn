#!/usr/bin/env bash
# Fast acceptance: cross-compile with a binary Go toolchain and run a registry
# package. tests/slow-acceptance.sh keeps the full source-build environment.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/lib.sh
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/acceptance.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
export THORN_HOME="$tmp/home" HOME="$tmp" THORN_CACHE=0
cp -r examples/cross "$tmp/cross"
sed -i 's|thorn.import("go", { platform: builder })|thorn.import("go-bin@1.27.5", { platform: builder })|' "$tmp/cross/package.js"
file "$(./bin/thorn build "$tmp/cross/package.js" --platform linux-arm64)/bin/demo" | grep -q 'ARM aarch64'
[[ $(./bin/thorn run go-bin@1.27.5 -- go version) == 'go version go1.27.5 linux/amd64' ]]
echo 'acceptance passed'
