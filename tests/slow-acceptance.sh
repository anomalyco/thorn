#!/usr/bin/env bash
# Opt-in full acceptance: the five-tool source environment, Node source builds
# and cross-compilation with the source-built Go toolchain.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/lib.sh
tests/environment.sh
./bin/thorn run node@24 -- node -e 'if (process.versions.node.split(".")[0] !== "24") process.exit(1)'
./bin/thorn run node@22 -- node -e 'if (process.versions.node.split(".")[0] !== "22") process.exit(1)'
file "$(./bin/thorn build examples/cross/package.js --platform linux-arm64)/bin/demo" | grep -q 'ARM aarch64'
echo 'slow acceptance passed'
