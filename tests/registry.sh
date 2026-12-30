#!/usr/bin/env bash
# An offline Git mirror changes independently of the executable and project locks.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "$PWD/.cache/registry.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
cli=$PWD/bin/thorn
export THORN_HOME=$tmp/home THORN_OFFLINE=1
unset THORN_REGISTRY THORN_REGISTRY_URL
repo=$tmp/mirror
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$repo.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/anomalyco/thorn-packages.git
git init -qb main "$repo"
cd "$repo"
commit() { git add -A; git -c user.name=test -c user.email=test@example.invalid commit -qm "$1"; }
reject() {
  if "$cli" "$@" >"$tmp/log" 2>&1; then echo "unexpected success: $*" >&2; exit 1; fi
  [[ -s $tmp/log ]]
}
mkdir probe .index
echo 'throw new Error("maintainer only")' > probe/resolve.js
echo 'throw new Error("do not execute")' > index.mjs
echo '{"description":"Registry fixture"}' > probe/package.json
echo 'export default thorn.build({name:"probe",version:thorn.version,script:"echo original"})' > probe/default.js
echo '{"versions":["1.0.0"]}' > .index/probe.json
mkdir limited
echo '{"description":"Linux only","platforms":["linux-amd64"]}' > limited/package.json
echo 'export default thorn.build({name:"limited",version:thorn.version,script:"echo linux"})' > limited/default.js
echo '{"versions":["1.0.0"]}' > .index/limited.json
commit original
rev=$(git rev-parse HEAD)

"$cli" versions node > "$tmp/embedded"
[[ -s $tmp/embedded ]]
reject registry
reject registry update extra
reject versions probe
"$cli" registry update | grep -F "$rev"
[[ $("$cli" versions probe) == 1.0.0 ]]
"$cli" info limited --json | jq -e '.platforms == ["linux-amd64"]' >/dev/null
"$cli" plan limited --platform linux-amd64 --json | jq -e '.steps[0] | .action.name == "limited" and .action.script == "echo linux"' >/dev/null
"$cli" plan probe --platform darwin-arm64 --json | jq -e '.steps[0].action.name == "probe"' >/dev/null
if "$cli" plan limited --platform darwin-arm64 >"$tmp/log" 2>&1; then echo "unexpected success: limited on darwin" >&2; exit 1; fi
grep -q 'limited is only available for linux-amd64, not darwin-arm64' "$tmp/log"
[[ ! -e $THORN_HOME/registry/tree/probe/resolve.js && ! -e $THORN_HOME/registry/tree/index.mjs ]]
cmp probe/package.json "$THORN_HOME/registry/tree/probe/package.json"
cat > "$tmp/project.js" <<'JS'
const probe = thorn.import("probe")
export default thorn.compose({info:probe.path("info")})
JS
"$cli" lock "$tmp/project.js"
grep -Fq "$rev" "$tmp/thorn.lock"

echo '{"versions":["2.0.0"],"aliases":{"lts":"2.0.0"}}' > .index/probe.json
sed -i s/original/new/ probe/default.js
commit second
echo '{"versions":["3.0.0"]}' > .index/probe.json
[[ $("$cli" versions probe) == 1.0.0 ]]
export THORN_REGISTRY_URL=$repo GIT_CONFIG_COUNT=0
"$cli" registry update
[[ $("$cli" versions probe) == 2.0.0 ]]
"$cli" versions probe --json | jq -e '.aliases == [{"name":"lts","version":"2.0.0"}]' >/dev/null
"$cli" plan probe@lts --json | jq -e '.steps[0] | .version=="2.0.0" and .action.script=="echo new"' >/dev/null
# Reconstruct the old recipe after eviction using the locked commit.
mv "$THORN_HOME/recipes" "$tmp/evicted"
"$cli" plan "$tmp/project.js" --json | jq -e '.steps[0] | .version=="1.0.0" and .action.script=="echo original"' >/dev/null
# A damaged recipe bundle is replaced on both locked and unlocked plans.
damaged=$(find "$THORN_HOME/recipes" -path '*/probe/default.js' -print -quit)
chmod u+w "$damaged"
: > "$damaged"
"$cli" plan "$tmp/project.js" --json 2>"$tmp/log" | jq -e '.steps[0] | .version=="1.0.0" and .action.script=="echo original"' >/dev/null
grep -q 'replacing damaged recipe bundle' "$tmp/log"
"$cli" plan probe@lts --json >/dev/null
for f in "$THORN_HOME"/recipes/*/probe/default.js; do
  if [[ $f != "$damaged" ]]; then
    chmod u+w "$f"
    : > "$f"
  fi
done
"$cli" plan probe@lts --json 2>"$tmp/log" | jq -e '.steps[0] | .version=="2.0.0" and .action.script=="echo new"' >/dev/null
grep -q 'replacing damaged recipe bundle' "$tmp/log"
[[ $(THORN_REGISTRY=$repo "$cli" versions probe) == 3.0.0 ]]
THORN_REGISTRY=$repo reject registry update

for bad in '{' '{"versions":[]}' '{"versions":["1","1"]}' '{"versions":["1"],"aliases":{"lts":"2"}}' \
  '{"versions":[{"version":"1","recipe":"./resolve.js"}]}'; do
  echo "$bad" > .index/probe.json
  commit invalid
  reject registry update
  [[ $("$cli" versions probe) == 2.0.0 ]]
done
rm .index/probe.json
commit incomplete
reject registry update
mkdir -p .index
echo '{"versions":["4.0.0"]}' > "$tmp/outside"
ln -s "$tmp/outside" .index/probe.json
commit symlink
reject registry update
THORN_REGISTRY_URL=https://example.invalid/registry.git reject registry update
grep -q offline "$tmp/log"
[[ $("$cli" versions probe) == 2.0.0 ]]

# A modified snapshot must fail closed; an explicit refresh repairs it.
index=$THORN_HOME/registry/tree/.index/probe.json
chmod u+w "$index"
echo '{"versions":["9.9.9"]}' > "$index"
reject versions probe
grep -q digest "$tmp/log"
rm .index/probe.json
echo '{"versions":["3.0.0"]}' > .index/probe.json
commit repaired
"$cli" registry update
[[ $("$cli" versions probe) == 3.0.0 ]]

# Registry package platforms must be a non-empty array of known platform names.
for bad in '{"description":"Linux only","platforms":[]}' '{"description":"Linux only","platforms":"linux-amd64"}' \
  '{"description":"Linux only","platforms":[1]}' '{"description":"Linux only","platforms":["bogus"]}'; do
  echo "$bad" > limited/package.json
  commit invalid-platform
  reject registry update
  grep -q 'platform' "$tmp/log"
  [[ $("$cli" info limited --json | jq -r '.platforms[0]') == linux-amd64 ]]
done
echo '{"description":"Linux only","platforms":["linux-amd64"]}' > limited/package.json
mkdir android
echo '{"description":"Android arm64 cross target","platforms":["android-arm64"]}' > android/package.json
echo 'export default thorn.build({name:"android",version:thorn.version,runsOn:"linux-amd64",script:"echo android"})' > android/default.js
echo '{"versions":["1.0.0"]}' > .index/android.json
mkdir iossim
echo '{"description":"iOS simulator cross target","platforms":["ios-sim-arm64","ios-arm64","darwin-amd64"]}' > iossim/package.json
echo 'export default thorn.build({name:"iossim",version:thorn.version,runsOn:"darwin-arm64",script:"echo ios"})' > iossim/default.js
echo '{"versions":["1.0.0"]}' > .index/iossim.json
commit repaired-platform
"$cli" registry update
[[ $("$cli" info limited --json | jq -r '.platforms[0]') == linux-amd64 ]]
"$cli" info android --json | jq -e '.platforms == ["android-arm64"]' >/dev/null
"$cli" plan android --platform android-arm64 --json | jq -e '.steps[0] | .action.name == "android" and .action.platform == "android-arm64" and .action.runsOn == "linux-amd64"' >/dev/null
if "$cli" plan android --platform linux-amd64 >"$tmp/log" 2>&1; then echo "unexpected success: android on linux-amd64" >&2; exit 1; fi
grep -q 'android is only available for android-arm64, not linux-amd64' "$tmp/log"
"$cli" plan iossim --platform ios-sim-arm64 --json | jq -e '.steps[0] | .action.name == "iossim" and .action.platform == "ios-sim-arm64" and .action.runsOn == "darwin-arm64"' >/dev/null

# A stored snapshot older than the embedded one is ignored offline.
legacy=$tmp/legacy
mkdir -p "$legacy/repo"
git init -qb main "$legacy/repo"
cd "$legacy/repo"
mkdir probe .index
echo 'export default thorn.build({name:"probe",version:"1.0.0",script:"echo legacy"})' > probe/default.js
echo '{"versions":["1.0.0"]}' > .index/probe.json
git add -A
GIT_AUTHOR_DATE=2000-01-01T00:00:00Z GIT_COMMITTER_DATE=2000-01-01T00:00:00Z \
  git -c user.name=test -c user.email=test@example.invalid commit -qm legacy
export THORN_HOME=$legacy/home THORN_REGISTRY_URL=$legacy/repo GIT_CONFIG_COUNT=0
"$cli" registry update >/dev/null
reject versions probe
chmod u+w "$THORN_HOME/registry/tree"
rm "$THORN_HOME/registry/tree/.revision-time"
reject versions probe
"$cli" versions node > "$legacy/embedded"
[[ -s $legacy/embedded ]]
