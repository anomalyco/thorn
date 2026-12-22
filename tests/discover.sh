#!/usr/bin/env bash
# Discovery only reads registry data, even for delegated and versioned recipes.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "$PWD/.cache/discovery.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
export CLI=$PWD/bin/thorn HOME=$tmp THORN_HOME=$tmp/data THORN_REGISTRY=$tmp/registry
export TERM=xterm-256color THORN_OFFLINE=1
cd "$tmp"
mkdir -p registry/{.index,alpha,beta,remote,tools}
echo '{"description":"A tiny SQL database","homepage":"https://example.org","platforms":["linux-amd64","darwin-arm64"]}' >registry/alpha/package.json
echo '{"versions":["2.9.0","3.0.0","2.10.0"],"aliases":{"lts":"2.9.0"}}' >registry/.index/alpha.json
echo '{"description":"Remote package","homepage":"https://example.org","delegate":{"latest":"github.com/example/remote@tag:latest"}}' >registry/remote/package.json
for f in alpha/default alpha/resolve beta/1 tools/resolve; do
  echo 'throw new Error("discovery ran JavaScript")' >"registry/$f.js"
done

[[ $("$CLI" search) == $'alpha\nbeta\nremote' ]]
[[ $("$CLI" search BET) == beta ]]
[[ $("$CLI" search sql) == alpha ]]
[[ -z $("$CLI" search nothing) ]]
"$CLI" info alpha --json | jq -e '.name == "alpha" and .version == "3.0.0" and .homepage == "https://example.org" and .description == "A tiny SQL database" and .platforms == ["linux-amd64","darwin-arm64"]' >/dev/null
"$CLI" info alpha@2 --json | jq -e '.version == "2.10.0"' >/dev/null
"$CLI" info alpha@lts --json | jq -e '.version == "2.9.0"' >/dev/null
"$CLI" info beta --json | jq -e '.name == "beta" and .description == "" and .recipe == "1.js" and (has("platforms") | not)' >/dev/null
"$CLI" info remote --json | jq -e '.description == "Remote package" and .repository == "github.com/example/remote@tag:latest"' >/dev/null
for spec in unknown alpha@bad ../alpha beta@2; do
  if "$CLI" info "$spec" >out 2>err; then exit 1; fi
  [[ ! -s out && -s err ]]
done
[[ -z $(find "$THORN_HOME"/{store,git,recipes,sources} -mindepth 1 -print -quit) ]]

NO_COLOR=1 script -qec '"$CLI" search sql' /dev/null >out
grep -q '^alpha  A tiny SQL database' out
NO_COLOR=1 script -qec '"$CLI" info alpha@lts' /dev/null >out
grep -q '^alpha@2.9.0' out
grep -q '^Platforms linux-amd64, darwin-arm64' out
grep -q '^Install .*thorn install alpha@lts' out
if grep -q $'\033' out; then exit 1; fi
mkdir -p registry/broken
echo 'throw new Error("discovery ran JavaScript")' >registry/broken/default.js
for bad in '{"platforms":[]}' '{"platforms":"linux-amd64"}' '{"platforms":[1]}' '{"platforms":["bogus"]}'; do
  echo "$bad" >registry/broken/package.json
  if "$CLI" info broken >out 2>err; then exit 1; fi
  [[ ! -s out ]]
  grep -q 'platform' err
done
echo 'discovery passed'
