#!/usr/bin/env bash
# Registry import addresses can derive their version placeholders from the importing recipe version.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .cache
testdir=$(mktemp -d "$PWD/.cache/import-version.XXXXXXXX")
trap 'chmod -R u+w "$testdir"; rm -rf "$testdir"' EXIT
export THORN_HOME="$testdir/home" THORN_REGISTRY="$testdir/registry" THORN_OFFLINE=1
cli=$PWD/bin/thorn
registry=$THORN_REGISTRY
project=$testdir/project
mkdir -p "$project" "$registry"/{.index,seed,same,once,next,tool,bad,negative,short}

cat > "$registry/seed/default.js" <<'JS'
export default thorn.build({ name: "seed", version: thorn.version, script: "true" })
JS
cat > "$registry/same/default.js" <<'JS'
export default thorn.build({ name: "same", version: thorn.version, script: "true" })
JS
cat > "$registry/once/default.js" <<'JS'
export default thorn.build({ name: "once", version: thorn.version, script: "true" })
JS
cat > "$registry/next/default.js" <<'JS'
export default thorn.build({ name: "next", version: thorn.version, script: "true" })
JS
cat > "$registry/tool/1.5.2.js" <<'JS'
const seed = thorn.import("seed@{major}.{minor-1}")
const same = thorn.import("same@{version}")
const once = thorn.import("once@{patch}")
const next = thorn.import("next@{major+1}")
export default thorn.build({
  name: "tool",
  version: thorn.version,
  tools: [seed, same, once, next],
  script: "true",
})
JS
cat > "$registry/bad/default.js" <<'JS'
const seed = thorn.import("seed@{bogus}")
export default thorn.build({ name: "bad", version: thorn.version, script: "true" })
JS
cat > "$registry/negative/default.js" <<'JS'
const seed = thorn.import("seed@{minor-1}")
export default thorn.build({ name: "negative", version: thorn.version, script: "true" })
JS
cat > "$registry/short/default.js" <<'JS'
const seed = thorn.import("seed@{patch}")
export default thorn.build({ name: "short", version: thorn.version, script: "true" })
JS

echo '{"versions":["1.4.0","1.4.2","1.4.1","1.3.9","1.5.0"]}' > "$registry/.index/seed.json"
echo '{"versions":["1.5.2","1.5.3"]}' > "$registry/.index/same.json"
echo '{"versions":["2.0.0","2.3.0","2.1.0"]}' > "$registry/.index/once.json"
echo '{"versions":["2.0.0","2.2.0"]}' > "$registry/.index/next.json"
echo '{"versions":["1.5.2"]}' > "$registry/.index/tool.json"
echo '{"versions":["1.5.2"]}' > "$registry/.index/bad.json"
echo '{"versions":["1.0.0"]}' > "$registry/.index/negative.json"
echo '{"versions":["1.5"]}' > "$registry/.index/short.json"

cd "$project"
cat > project.js <<'JS'
const tool = thorn.import("tool@1.5.2")
export default [tool]
JS
"$cli" lock
jq -e '.packages["root:tool@1.5.2"].version == "1.5.2"' thorn.lock >/dev/null
jq -e '[.packages | to_entries[] | select(.key | endswith(":seed@1.4")) | .value.version] == ["1.4.2"]' thorn.lock >/dev/null
jq -e '[.packages | to_entries[] | select(.key | endswith(":same@1.5.2")) | .value.version] == ["1.5.2"]' thorn.lock >/dev/null
jq -e '[.packages | to_entries[] | select(.key | endswith(":once@2")) | .value.version] == ["2.3.0"]' thorn.lock >/dev/null
jq -e '[.packages | to_entries[] | select(.key | endswith(":next@2")) | .value.version] == ["2.2.0"]' thorn.lock >/dev/null
"$cli" plan --json | jq -e '[.steps[] | select(.action.name == "seed") | .version] == ["1.4.2"]' >/dev/null

# Locking again stays byte-for-byte stable.
cp thorn.lock before
"$cli" lock
cmp before thorn.lock

# Locked resolution replays offline without consulting the changed index.
echo '{"versions":["1.4.0","1.4.2","1.4.1","1.3.9","1.5.0","1.4.3"]}' > "$registry/.index/seed.json"
THORN_OFFLINE=1 "$cli" plan --json | jq -e '[.steps[] | select(.action.name == "seed") | .version] == ["1.4.2"]' >/dev/null
"$cli" update --only seed@1.4
jq -e '[.packages | to_entries[] | select(.key | endswith(":seed@1.4")) | .value.version] == ["1.4.3"]' thorn.lock >/dev/null
echo '{"versions":["1.4.0","1.4.2","1.4.1","1.3.9","1.5.0","1.4.3","1.4.4"]}' > "$registry/.index/seed.json"
"$cli" update --only seed
jq -e '[.packages | to_entries[] | select(.key | endswith(":seed@1.4")) | .value.version] == ["1.4.4"]' thorn.lock >/dev/null

errors=$testdir/errors
mkdir -p "$errors"/{project,relative,gitaddr,gitmod,bad,negative,short}

# A project file has no version to substitute.
cat > "$errors/project/project.js" <<'JS'
const seed = thorn.import("seed@{major}")
export default [seed]
JS
if "$cli" plan "$errors/project/project.js" 2>"$errors/error"; then exit 1; fi
grep -q 'version placeholder requires a package version' "$errors/error"
grep -q 'seed@{major}' "$errors/error"
grep -q "$errors/project/project.js" "$errors/error"

# Placeholders belong only to registry addresses.
cat > "$errors/relative/project.js" <<'JS'
const seed = thorn.import("./seed@{major}.js")
export default [seed]
JS
if "$cli" plan "$errors/relative/project.js" 2>"$errors/error"; then exit 1; fi
grep -q 'version placeholders require a registry package import' "$errors/error"
grep -q './seed@{major}.js' "$errors/error"

cat > "$errors/gitaddr/project.js" <<'JS'
const seed = thorn.import("github.com/example/seed@{major}")
export default [seed]
JS
if "$cli" plan "$errors/gitaddr/project.js" 2>"$errors/error"; then exit 1; fi
grep -q 'version placeholders require a registry package import' "$errors/error"
grep -q 'github.com/example/seed@{major}' "$errors/error"

# A git module has no selected catalog version either.
gitsrc=$testdir/gitmodule
git init -qb main "$gitsrc"
cat > "$gitsrc/thorn.js" <<'JS'
const seed = thorn.import("seed@{major}")
export default thorn.build({ name: "gitmod", script: "true" })
JS
git -C "$gitsrc" add thorn.js
git -C "$gitsrc" -c user.name=test -c user.email=test@example.invalid commit -qm init
cat > "$errors/gitmod/project.js" <<JS
const mod = thorn.import("file://$gitsrc@main")
export default mod
JS
if "$cli" lock "$errors/gitmod/project.js" 2>"$errors/error"; then exit 1; fi
grep -q 'version placeholder requires a package version' "$errors/error"
grep -q 'seed@{major}' "$errors/error"
grep -q 'thorn.js' "$errors/error"

# Malformed placeholders name the importing file and the literal address.
cat > "$errors/bad/project.js" <<'JS'
const bad = thorn.import("bad@1.5.2")
export default [bad]
JS
if "$cli" plan "$errors/bad/project.js" 2>"$errors/error"; then exit 1; fi
grep -q 'malformed version placeholder' "$errors/error"
grep -q 'seed@{bogus}' "$errors/error"
grep -q 'bad/default.js' "$errors/error"

# Negative results and missing components are errors rather than clamping.
cat > "$errors/negative/project.js" <<'JS'
const bad = thorn.import("negative@1.0.0")
export default [bad]
JS
if "$cli" plan "$errors/negative/project.js" 2>"$errors/error"; then exit 1; fi
grep -q 'would be negative' "$errors/error"
grep -q 'seed@{minor-1}' "$errors/error"
grep -q 'negative/default.js' "$errors/error"

cat > "$errors/short/project.js" <<'JS'
const bad = thorn.import("short@1.5")
export default [bad]
JS
if "$cli" plan "$errors/short/project.js" 2>"$errors/error"; then exit 1; fi
grep -q 'has no patch component' "$errors/error"
grep -q 'seed@{patch}' "$errors/error"
grep -q 'short/default.js' "$errors/error"

echo 'import version passed'
