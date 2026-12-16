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

# Even the last corrupt candidate must stop the entire sweep.
echo mine > "${old[2]}/notes"
refuse --apply
rm "${old[2]}/notes"
mv "$store" real
ln -s "$tmp/real" "$store"
refuse --apply
rm "$store"
mv real "$store"

"$cli" gc --apply
for path in "${old[@]}"; do [[ ! -e $path ]]; done
[[ -d $legacy && $(cat "$store/notes") == mine && $(probe) == 3.0.0 ]]
"$cli" rollback
[[ $(probe) == 2.0.0 ]]
[[ $("$cli" gc) == 'nothing to remove' ]]
echo 'local gc passed'
