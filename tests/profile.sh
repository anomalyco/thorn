#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
cli=$PWD/bin/thorn
tmp=$(mktemp -d "$PWD/.cache/profile.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
export HOME=$tmp THORN_HOME=$tmp/data THORN_REGISTRY=$tmp/registry
export PATH="$HOME/.local/bin:$PATH" THORN_OFFLINE=1
mkdir -p "$THORN_REGISTRY"/{probe,other} "$HOME/.local/bin"
cd "$tmp"
echo broken > thorn.lock
touch probe
cat > registry/probe/default.js <<'JS'
export default thorn.build({
  name: "probe", version: thorn.version,
  env: { V: thorn.version },
  script: `
    mkdir -p "$out/bin"
    printf '#!/bin/sh\\necho %s\\n' "$V" > "$out/bin/probe"
    chmod +x "$out/bin/probe"
    if test "$V" = 1.0.0; then cp "$out/bin/probe" "$out/bin/old"; fi
  `,
})
JS
mkdir registry/.index
echo '{"versions":["1.0.0","2.0.0"]}' > registry/.index/probe.json
sed 's/probe/other/g' registry/probe/default.js > registry/other/default.js
"$cli" install probe@1
[[ $(probe) == 1.0.0 && $(old) == 1.0.0 ]]
[[ $("$cli" list) == probe@1.0.0 ]]
echo mine > .local/bin/other
if "$cli" install probe@2 other@2.0.0; then exit 1; fi
[[ $(probe) == 1.0.0 && $(cat .local/bin/other) == mine ]]
rm .local/bin/other
"$cli" install probe other@2.0.0
[[ $(probe) == 2.0.0 && $(other) == 2.0.0 && ! -L .local/bin/old ]]
[[ $(cat thorn.lock) == broken ]]
"$cli" uninstall probe
[[ ! -L .local/bin/probe && $(other) == 2.0.0 ]]
rm .local/bin/other
echo replaced > .local/bin/other
"$cli" uninstall other
[[ $(cat .local/bin/other) == replaced && -z $("$cli" list) ]]
echo 'user profile passed'
