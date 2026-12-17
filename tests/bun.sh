#!/usr/bin/env bash
# A Bun install in a fetch step from the npm registry, then an offline build
# that reuses it, and the machine's pin of what was fetched.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/lib.sh
cli=$PWD/bin/thorn
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/bun-test.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
export THORN_HOME=$tmp/home HOME=$tmp THORN_CACHE=0
cd "$tmp"
mkdir deps src
echo '{"name":"example","dependencies":{"semver":"7.8.5"}}' >deps/package.json
cat >deps/bun.lock <<'JSON'
{
  "lockfileVersion": 1,
  "configVersion": 1,
  "workspaces": {
    "": { "name": "example", "dependencies": { "semver": "7.8.5" } },
  },
  "packages": {
    "semver": ["semver@7.8.5", "", { "bin": { "semver": "bin/semver.js" } }, "sha512-Y7/KDsb8LjooZpwaqGyulO6DQlksgCncchHGk+sZIY4SBvUocMBEFH5Ur1fI4dV+Jvl0w6cjvucaIi40puRioA=="],
  },
}
JSON
echo 'console.log(require("semver").inc("1.2.3", "minor"))' >src/main.js
cat > thorn.js <<'JS'
const bun = thorn.import("bun@1.4.4")
const deps = thorn.build({
  name: "example-deps", version: "1.0.0", source: "./deps", tools: [bun], network: true,
  script: `
    bun install --frozen-lockfile --ignore-scripts --backend=copyfile
    mv node_modules "$out/"
  `,
})
export default thorn.build({
  name: "example", version: "1.0.0", source: "./src", tools: [bun], env: { DEPS: deps.path() },
  script: `
    cp -R "$DEPS/node_modules" .
    chmod -R u+w node_modules
    NODE_PATH="$PWD/node_modules" bun --no-install main.js > "$out/result"
  `,
})
JS
out=$("$cli" build thorn.js)
[[ $(cat "$out/result") == 1.3.0 ]]
ls "$THORN_HOME"/sources/fetch-*.pin >/dev/null
export THORN_OFFLINE=1
touch src/rebuild
out=$("$cli" build thorn.js)
[[ $(cat "$out/result") == 1.3.0 ]]
touch deps/refetch
if "$cli" build thorn.js >log 2>&1; then exit 1; fi
grep -q 'offline: example-deps@1.0.0 fetches from the network' log
echo 'Bun fetch passed'
