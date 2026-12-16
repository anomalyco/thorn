#!/usr/bin/env bash
# A clean dependency install, offline rebuild, and a poisoned cache entry.
set -euo pipefail
cd "$(dirname "$0")/.."
cli=$PWD/bin/thorn
tmp=$(mktemp -d "$PWD/.cache/bun-test.XXXXXXXX")
trap 'find "$tmp" -type d -exec chmod u+w {} +; rm -rf "$tmp"' EXIT
export THORN_HOME=$tmp/home HOME=$tmp THORN_CACHE=0
unset THORN_REGISTRY THORN_OFFLINE
cd "$tmp"
mkdir src
echo '{"name":"example","dependencies":{"semver":"7.8.5"}}' >src/package.json
cat >src/bun.lock <<'JSON'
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
cat > thorn.js <<'JS'
const bun = thorn.import("bun@1.4.4")
export default thorn.build({
  name: "example", source: "./src", tools: [bun], vendor: { bun: ["."] },
  script: `
    BUN_INSTALL_CACHE_DIR="$PWD/.thorn-bun" bun install --offline --ignore-scripts --frozen-lockfile
    NODE_PATH="$PWD/node_modules" bun --no-install -e 'console.log(require("semver").inc("1.2.3", "minor"))' > "$out/result"
  `,
})
JS
out=$("$cli" build thorn.js)
[[ $(cat "$out/result") == 1.3.0 ]]
export THORN_OFFLINE=1
touch src/rebuild
out=$("$cli" build thorn.js)
[[ $(cat "$out/result") == 1.3.0 ]]
cache=$(find "$THORN_HOME/sources" -type f | grep -E '/[0-9a-f]{128}$')
echo broken > "$cache"
touch src/recheck
if "$cli" build thorn.js >log 2>&1; then exit 1; fi
grep -q 'downloading again: corrupt source' log
grep -q 'offline: missing https://registry.npmjs.org/semver/' log
echo 'Bun vendoring passed'
