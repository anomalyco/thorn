#!/usr/bin/env bash
# Verify that the local indexes tell the truth without building or calling any resolver.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .cache
testdir=$(mktemp -d "$PWD/.cache/catalog.XXXXXXXX")
trap 'chmod -R u+w "$testdir"; rm -rf "$testdir"' EXIT
export THORN_HOME=$testdir THORN_OFFLINE=1
unset THORN_REGISTRY THORN_REGISTRY_URL
cli=$PWD/bin/thorn
cd "$testdir"
"$cli" search >packages
[[ $(wc -l <packages) -ge 100 ]]
while read -r name; do
  "$cli" info "$name" --json | jq -e --arg name "$name" '
    .name == $name and (.build|length)>0 and (.description|length)>0 and (.version|length)>0 and
    (.homepage|startswith("https://"))' >/dev/null || { echo "bad metadata: $name";exit 1; }
done <packages
# Every source is unpinned, so planning would download; info reads the index alone.
latest=$(jq -r '.aliases.latest // .versions[0]' "$OLDPWD/../thorn-packages/.index/zlib.json")
"$cli" info zlib --json | jq -e --arg v "$latest" '.version==$v' >/dev/null
# An exact release missing from the snapshot stays requestable, except from a fixed index.
"$cli" info jq@999.99.99 --json | jq -e '.version=="999.99.99"' >/dev/null
if "$cli" info libc@999.99.99 >/dev/null 2>&1; then exit 1; fi
[[ ! -s thorn.lock && -z $(ls -A "$testdir/sources") ]]
echo "catalog passed: $(wc -l <packages) packages"
