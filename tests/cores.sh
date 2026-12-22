#!/usr/bin/env bash
# Runtime core hints stay out of build keys and yield to recipe env overrides.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/lib.sh
cli=$PWD/bin/thorn
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/cores.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
export HOME=$tmp THORN_HOME=$tmp/data THORN_OFFLINE=1 LC_ALL=C
cd "$tmp"

cat > cores.js <<'JS'
export default thorn.build({
  name: "cores",
  script: `
    {
      echo "$THORN_CORES"
      echo "$MAKEFLAGS"
      echo "$CARGO_BUILD_JOBS"
      echo "$GOMAXPROCS"
      echo "$CMAKE_BUILD_PARALLEL_LEVEL"
    } > "$out/values"
  `,
})
JS

first=$(THORN_CORES=2 "$cli" build cores.js --json)
echo "$first" | jq -e '.built == 1 and .reused == 0' >/dev/null
path=$(echo "$first" | jq -r '.roots[0].path')
printf '%s\n' 2 -j2 2 2 2 >expected
cmp expected "$path/values"
second=$(THORN_CORES=4 "$cli" build cores.js --json)
echo "$second" | jq -e --arg path "$path" '.built == 0 and .reused == 1 and .roots[0].path == $path' >/dev/null

cat > override.js <<'JS'
export default thorn.build({
  name: "override", env: { MAKEFLAGS: "-j1" },
  script: `
    {
      echo "$THORN_CORES"
      echo "$MAKEFLAGS"
      echo "$CARGO_BUILD_JOBS"
      echo "$GOMAXPROCS"
      echo "$CMAKE_BUILD_PARALLEL_LEVEL"
    } > "$out/values"
  `,
})
JS
over=$(THORN_CORES=4 "$cli" build override.js --json)
echo "$over" | jq -e '.built == 1' >/dev/null
path=$(echo "$over" | jq -r '.roots[0].path')
printf '%s\n' 4 -j1 4 4 4 >expected
cmp expected "$path/values"
echo 'cores passed'
