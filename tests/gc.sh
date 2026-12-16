#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
cli=${THORN_BIN:-"$PWD/bin/thorn"}
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/gc.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
export HOME=$tmp THORN_HOME=$tmp/data THORN_REGISTRY=$tmp/registry THORN_OFFLINE=1
export PATH="$HOME/.local/bin:$PATH"
cd "$tmp"
mkdir -p registry/{probe,.index}
echo '{"versions":["1.0.0","2.0.0","3.0.0"]}' > registry/.index/probe.json
cat > registry/probe/default.js <<'JS'
const value = thorn.build({
  name: "value", env: { V: thorn.version }, script: 'echo "$V" > "$out/data"',
})
const middle = thorn.build({
  name: "middle", env: { DATA: value.path("data") }, script: 'ln -s "$DATA" "$out/link"',
})
export default thorn.build({
  name: "probe", version: thorn.version, env: { LINK: middle.path("link") },
  script: `
    mkdir "$out/bin"
    printf '#!/bin/sh\\ncat "%s"\\n' "$LINK" > "$out/bin/probe"
    chmod +x "$out/bin/probe"
  `,
})
JS

store=$THORN_HOME/store
profile=$THORN_HOME/profile
"$cli" gc
"$cli" install probe@1
old=("$store"/*)
[[ ${#old[@]} == 3 ]]
"$cli" install probe@2
"$cli" install probe@3
echo mine > "$store/notes"
legacy="$store/$(printf 'a%.0s' {1..64})-old"
mkdir -p "$legacy/files/out"
touch "$legacy/plan.json" "$legacy/inputs.json"
"$cli" gc > preview
[[ $(grep -c '^would remove ' preview) == 3 ]]
for path in "${old[@]}"; do
  grep -Fx "would remove ${path##*/}" preview
  [[ -d $path ]]
done

refuse() {
  if "$cli" gc "$@"; then exit 1; fi
  for path in "${old[@]}"; do [[ -d $path ]]; done
}
refuse --apply extra
mv "$profile/previous/outputs/probe" saved
refuse --apply
mv saved "$profile/previous/outputs/probe"
mv "$profile/outputs/probe" saved
ln -s "$tmp" "$profile/outputs/probe"
refuse --apply
rm "$profile/outputs/probe"
mv saved "$profile/outputs/probe"

mv "$store" real
ln -s "$tmp/real" "$store"
refuse --apply
rm "$store"
mv real "$store"

# Unreachable records go even when damaged or half removed by a killed gc.
chmod u+w "${old[2]}"
rm "${old[2]}/digest"
echo mine > "${old[2]}/.DS_Store"
# Records written under an older policy no longer verify, but are collectable.
chmod u+w "${old[1]}" "${old[1]}/identity.json"
sed -i.bak 's/-v[0-9]*"/-v1"/' "${old[1]}/identity.json"
rm "${old[1]}/identity.json.bak"
grep -q -- '-v1"' "${old[1]}/identity.json"
# Runtimes of other versions, unnamed sources and dead runs are reclaimed too.
mkdir -p "$THORN_HOME/runtime/stale/bin" "$THORN_HOME/tmp/run-dead/out"
chmod -R a-w "$THORN_HOME/runtime/stale" "$THORN_HOME/tmp/run-dead"
blob=$(printf 'b%.0s' {1..64})
echo old > "$THORN_HOME/sources/$blob"
echo "$blob" > "$THORN_HOME/sources/$blob.pin"
"$cli" gc > preview
grep -Fx 'would remove runtime/stale' preview
grep -Fx "would remove sources/$blob" preview
[[ -d $THORN_HOME/tmp/run-dead ]]
if command -v flock >/dev/null; then
  # Readers share the store lock; writers say why they wait.
  flock -s "$THORN_HOME/lock" sleep 2 &
  sleep 0.5
  timeout 1 "$cli" list >/dev/null
  "$cli" gc --apply 2>err
  wait
  grep -q 'waiting for another Thorn process' err
else
  "$cli" gc --apply
fi
for path in "${old[@]}"; do [[ ! -e $path ]]; done
[[ ! -e $THORN_HOME/runtime/stale && ! -e $THORN_HOME/sources/$blob && -f $THORN_HOME/sources/$blob.pin ]]
[[ ! -e $THORN_HOME/tmp/run-dead && -z $(ls -A "$THORN_HOME/tmp") && $(ls "$THORN_HOME/runtime" | wc -l) == 1 ]]
[[ -d $legacy && $(cat "$store/notes") == mine && $(probe) == 3.0.0 ]]

# A damaged or half-written record is rebuilt instead of failing forever.
out=$(readlink "$profile/outputs/probe")
chmod u+w "$out/bin/probe"
echo broken > "$out/bin/probe"
"$cli" install probe@3
[[ $(probe) == 3.0.0 ]]
record=${out%/files/*}
chmod u+w "$record"
rm "$record/digest"
"$cli" install probe@3
[[ $(probe) == 3.0.0 && -f $record/digest ]]
"$cli" rollback
[[ $(probe) == 2.0.0 ]]
[[ $("$cli" gc) == 'nothing to remove' ]]
echo 'local gc passed'
