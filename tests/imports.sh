#!/usr/bin/env bash
# Imports are discovered at any depth; non-literal calls and template text stay unlinked.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .cache
testdir=$(mktemp -d "$PWD/.cache/imports.XXXXXXXX")
trap 'chmod -R u+w "$testdir"; rm -rf "$testdir"' EXIT
export THORN_HOME="$testdir/home" THORN_REGISTRY="$testdir/registry" THORN_OFFLINE=1
cli=$PWD/bin/thorn
registry=$THORN_REGISTRY
project=$testdir/project
mkdir -p "$project" "$testdir/lock" "$registry"/{.index,seed,linux-only}

cat > "$registry/seed/default.js" <<'JS'
export default thorn.build({ name: "seed", version: "1.0.0", script: "true" })
JS
echo '{"versions":["1.0.0"]}' > "$registry/.index/seed.json"
cat > "$registry/linux-only/default.js" <<'JS'
export default thorn.build({ name: "linux-only", version: "1.0.0", script: "true" })
JS
echo '{"platforms":["linux-amd64"]}' > "$registry/linux-only/package.json"
echo '{"versions":["1.0.0"]}' > "$registry/.index/linux-only.json"

cat > "$project/leaf.js" <<'JS'
export default thorn.build({ name: "leaf", version: "1.0.0", script: "true" })
JS
cat > "$project/patched.js" <<'JS'
export default thorn.build({ name: "patched", version: "1.0.0", script: "true" })
JS
cat > "$project/target.js" <<'JS'
throw new Error("unreplaced target evaluated")
export default thorn.build({ name: "target", version: "1.0.0", script: "true" })
JS
cat > "$project/base.js" <<'JS'
const target = thorn.import("./target.js")
export default thorn.build({ name: "base", version: "1.0.0", tools: [target], script: "true" })
JS

cat > "$project/forms.js" <<'JS'
function helper() {
  return thorn.import("seed")
}
let deps = []
if (thorn.platform.startsWith("linux-")) {
  deps.push(thorn.import("./leaf.js"))
}
const holder = { pkg: helper() }
const picked = thorn.platform.startsWith("linux-") ? holder.pkg : thorn.import("seed")
deps.push(picked)
export default thorn.build({
  name: "forms",
  version: "1.0.0",
  tools: deps,
  script: "true",
})
JS
cat > "$project/inside.js" <<'JS'
export default thorn.build({
  name: "inside",
  version: "1.0.0",
  tools: [thorn.import("seed")],
  script: "true",
})
JS
cat > "$project/conditional.js" <<'JS'
const linuxAmd64 = thorn.platform === "linux-amd64"
export default thorn.build({
  name: "conditional",
  version: "1.0.0",
  tools: linuxAmd64 ? [thorn.import("linux-only")] : [],
  script: "true",
})
JS
cat > "$project/required.js" <<'JS'
const linux = thorn.import("linux-only")
export default thorn.build({
  name: "required",
  version: "1.0.0",
  tools: [linux],
  script: "true",
})
JS
cat > "$project/bad.js" <<'JS'
const name = "seed"
export default thorn.build({
  name: "bad",
  version: "1.0.0",
  tools: [thorn.import(name)],
  script: "true",
})
JS
cat > "$project/text.js" <<'JS'
// thorn.import("fake-comment")
/* thorn.import("fake-block") */
export default thorn.build({
  name: "text",
  version: "1.0.0",
  script: `echo ${"ok"} && echo 'thorn.import("fake-template")'`,
})
JS
cat > "$project/plain.js" <<'JS'
export default thorn.build({
  name: "plain",
  version: "1.0.0",
  script: `echo 'thorn.import("fake-plain")'`,
})
JS
cat > "$project/replace.js" <<'JS'
export default thorn.build({
  name: "replace",
  version: "1.0.0",
  tools: [
    thorn.import("./base.js", {
      replace: { "./target.js": "./patched.js" },
    }),
  ],
  script: "true",
})
JS

cd "$project"
"$cli" plan forms.js --json | jq -e '[.steps[].action.name] as $names | ($names | index("forms")) != null and ($names | index("seed")) != null and ($names | index("leaf")) != null' >/dev/null
"$cli" plan inside.js --json | jq -e '[.steps[].action.name] | index("seed") != null' >/dev/null

# A dead branch is statically linked but never evaluated on this platform.
"$cli" plan conditional.js --platform darwin-arm64 --json | jq -e '.steps | map(select(.action.name == "conditional")) | .[0].action.tools == []' >/dev/null
"$cli" plan conditional.js --platform linux-amd64 --json | jq -e '[.steps[].action.name] | index("linux-only") != null' >/dev/null
cp "$project/conditional.js" "$testdir/lock/conditional.js"
cd "$testdir/lock"
"$cli" lock conditional.js > "$testdir/lock/log" 2>&1
if grep -q 'does not cover darwin-arm64' "$testdir/lock/log"; then cat "$testdir/lock/log" >&2; exit 1; fi
cd "$project"

# An executed import checks the package platforms before loading its recipe.
if "$cli" plan required.js --platform darwin-arm64 >"$testdir/out" 2>"$testdir/err"; then echo "unexpected success: linux-only on darwin" >&2; exit 1; fi
grep -q 'linux-only is only available for linux-amd64, not darwin-arm64' "$testdir/err"
"$cli" plan required.js --platform linux-amd64 --json >/dev/null

if "$cli" plan bad.js >"$testdir/out" 2>"$testdir/err"; then echo "unexpected success: non-literal import" >&2; exit 1; fi
grep -q 'thorn.import requires a literal address' "$testdir/err"

"$cli" plan text.js --json | jq -e '[.steps[].action.name] == ["text"]' >/dev/null
"$cli" plan plain.js --json | jq -e '[.steps[].action.name] == ["plain"]' >/dev/null
"$cli" plan replace.js --json | jq -e '[.steps[].action.name] as $names | ($names | index("patched")) != null and ($names | index("target")) == null' >/dev/null

cat > "$project/config.js" <<'JS'
const options = { replace: { "./missing.js": "./also-missing.js" } }
export default thorn.build({ name: "config", version: "1.0.0", env: { INERT: JSON.stringify(options) }, script: "true" })
JS
"$cli" plan config.js --json | jq -e '[.steps[].action.name] == ["config"]' >/dev/null

echo 'imports passed'
