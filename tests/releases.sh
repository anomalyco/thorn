#!/usr/bin/env bash
# Test both sides of a handoff without contacting GitHub, using a local Git transport.
set -euo pipefail
cd "$(dirname "$0")/.."
testdir=$(mktemp -d "$PWD/.cache/releases.XXXXXXXX")
trap 'chmod -R u+w "$testdir"; rm -rf "$testdir"' EXIT
export THORN_HOME="$testdir/home" THORN_REGISTRY="$testdir/registry"
unset THORN_OFFLINE
project=$testdir/project
repo=$testdir/owned
cli=$PWD/bin/thorn
mkdir -p "$project" "$THORN_REGISTRY/probe"
echo '{"build":"source","description":"Probe","homepage":"https://example.invalid","license":"MIT"}' > "$THORN_REGISTRY/probe/package.json"
delegate() {
  local file=$THORN_REGISTRY/probe/package.json tmp=$THORN_REGISTRY/probe/.package.json
  jq -S --arg pattern "$1" --arg target "$2" '.delegate = ((.delegate // {}) + {($pattern): $target})' "$file" > "$tmp"
  mv "$tmp" "$file"
}
cd "$THORN_REGISTRY"
git init -qb main .
git init -qb main "$repo"
commit() { git add .;git -c user.name=test -c user.email=test@example.invalid commit -qm "$1"; }
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$repo.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/example/owned
for recipe in 1 1.2 1.2.0 thorn; do
  cat > "probe/$recipe.js" <<JS
export default thorn.build({
  name: "probe", version: thorn.version, env:{ VERSION: thorn.version, RECIPE:"$recipe" },
  script: 'echo "\$RECIPE:\$VERSION" > "\$out/info"'
})
JS
done
commit original
check() {
  local actual
  actual=$("$cli" build "$1")
  [[ $(cat "$actual/info") == "$2" ]] || { cat "$actual/info";exit 1; }
}
check probe@1.2.0 '1.2.0:1.2.0'
check probe@1.2.99 '1.2:1.2.99'
check probe@1.10.0 '1:1.10.0'
cat > "$project/project.js" <<'JS'
const a = thorn.import("probe@1.10.0")
const b = thorn.import("probe@1.2.1")
export default thorn.compose({first:a.path("info"),second:b.path("info")})
JS
"$cli" lock "$project/project.js"
sed -i 's/RECIPE:"1"/RECIPE:"new"/' probe/1.js
THORN_HOME="$testdir/clean" THORN_OFFLINE=1 "$cli" plan "$project/project.js" --json | jq -e '.steps[0].action.env[] | select(.name=="RECIPE" and .value.text=="1")' > /dev/null
original=$("$cli" build "$project/project.js")
[[ $(cat "$original/first") == '1:1.10.0' ]]
"$cli" update "$project/project.js" --only probe@1.10.0
updated=$("$cli" build "$project/project.js")
[[ $(cat "$updated/first") == 'new:1.10.0' && $(cat "$updated/second") == '1.2:1.2.1' ]]
# Later versions move to a project-owned repository. A branch is not a named release.
delegate '2.*' 'github.com/example/owned@tag:v{version}'
delegate latest github.com/example/owned@tag:v2.0.0
delegate 2 github.com/example/owned@tag:v2.0.0
(
  cd "$repo"
  echo upstream > message
  cat >thorn.js <<'JS'
export default thorn.build({ name:"probe", source:".", script:'cp message "$out/info"' })
JS
  commit first
  git tag v2.0.0
  git tag v2.1.1
)
check probe upstream
check probe@1.2.0 '1.2.0:1.2.0'
check probe@2.1.1 upstream
# A new upstream tag needs no registry edit.
git -C "$repo" tag v2.1.2
check probe@2.1.2 upstream
# More-specific exceptions win. The locked local branch remains replayable.
cp probe/1.2.0.js probe/2.1.2.js
check probe@2.1.2 '1.2.0:2.1.2'
delegate '1.10.*' 'github.com/example/owned@tag:v2.0.0'
check probe@1.10.0 upstream
THORN_OFFLINE=1 "$cli" plan "$project/project.js" --json | jq -e '.steps[0].action.env[] | select(.name=="RECIPE" and .value.text=="new")' >/dev/null
if "$cli" plan probe@main >/dev/null 2>&1;then exit 1;fi
(
  cd "$repo"
  echo changed > message
  commit changed
)
check probe@2.0.0 upstream
# The client consumes generated data, never the resolver.
mkdir .index
echo 'throw new Error("registry only")' > probe/resolve.js
sed 's/RECIPE:"thorn"/RECIPE:"special"/' probe/thorn.js > probe/special.js
cat > .index/probe.json <<'JSON'
{
  "versions":["1.2.9","1.11.1","1.2.10","1.12.0-rc.1","1.2.0","3.4","3.4.1",
    {"version":"edge-7","recipe":"./special.js"},
    {"version":"4.0.0","recipe":"github.com/example/owned@tag:v2.0.0"}],
  "aliases":{"latest":"1.11.1","lts":"1.2.10","nightly":"edge-7"}
}
JSON
list=$("$cli" versions probe)
[[ $list == 4.0.0$'\n'* && $list == *edge-7* ]]
"$cli" versions probe --json | jq -e '.aliases | any(.name == "lts" and .version == "1.2.10")' >/dev/null
check probe 'new:1.11.1'
check probe@1 'new:1.11.1'
check probe@1.2 '1.2:1.2.10'
check probe@lts '1.2:1.2.10'
check probe@1.2.0 '1.2.0:1.2.0'
check probe@1.2.99 '1.2:1.2.99'
check probe@3.4 'thorn:3.4'
check probe@3.5 'thorn:3.5'
sed 's/RECIPE:"thorn"/RECIPE:"default"/' probe/thorn.js > probe/default.js
check probe@3.5 'default:3.5'
check probe@1.2.99 '1.2:1.2.99'
check probe@edge-7 'special:edge-7'
check probe@nightly 'special:edge-7'
check probe@4 upstream
check probe@2.1.1 upstream
for missing in 5 1.12 1.20 main;do
  if "$cli" plan "probe@$missing" >/dev/null 2>&1;then exit 1;fi
done
# Pre-index pins still work; scoped updates refresh only the requested selector.
THORN_OFFLINE=1 "$cli" plan "$project/project.js" >/dev/null
(
  mkdir "$testdir/index-project"
  cd "$testdir/index-project"
  cat > project.js <<'JS'
const a = thorn.import("probe@1")
const b = thorn.import("probe@1.2")
export default [a,b]
JS
  "$cli" lock
  index=$THORN_REGISTRY/.index/probe.json
  echo '{"versions":["1.13.0","1.2.11","2.0.0-rc.1"]}' > "$index"
  check probe 'new:1.13.0'
  check probe@1 'new:1.11.1'
  "$cli" update --only probe@1
  jq -e '.packages["root:probe@1"].version=="1.13.0" and .packages["root:probe@1.2"].version=="1.2.10"' thorn.lock >/dev/null
  echo broken > "$index"
  THORN_OFFLINE=1 "$cli" plan >/dev/null
  check probe@1.2 '1.2:1.2.10'
)
rm .index/probe.json
cd "$project"
cat > project.js <<'JS'
const direct = thorn.import("github.com/example/owned@main")
const fork = thorn.import("probe@2", {source:"github.com/example/owned@v2.0.0"})
const local = thorn.import("probe@2", {source:"./checkout"})
const stock = thorn.import("probe@2")
export default thorn.compose({
  direct:direct.path("info"), fork:fork.path("info"),
  local:local.path("info"), stock:stock.path("info"),
})
JS
mkdir checkout
echo local > checkout/message
"$cli" lock
out=$(THORN_OFFLINE=1 "$cli" build)
[[ $(cat "$out/direct") == changed && $(cat "$out/fork") == upstream && $(cat "$out/local") == local && $(cat "$out/stock") == upstream ]]
echo 'release resolution passed'
