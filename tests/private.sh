#!/usr/bin/env bash
# A private package needs only its pinned recipe and the matching release asset.
set -euo pipefail
cd "$(dirname "$0")/.."
cli=$PWD/bin/thorn
tmp=$(mktemp -d "$PWD/.cache/private.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
cd "$tmp"
export HOME=$tmp THORN_HOME=$tmp/store THORN_REGISTRY=$tmp/reg
export PATH="$tmp/bin:$PATH" THORN_GITHUB_REPO=example/tools
unset THORN_OFFLINE
mkdir -p reg/probe bin
commit=1234567890123456789012345678901234567890
echo "{\"description\":\"Private probe\",\"homepage\":\"https://example.invalid\",\"delegate\":{\"latest\":\"github.com/example/tools@commit:$commit\"}}" > reg/probe/package.json
echo 'const tool = thorn.import("probe")
export default tool' > project.js
echo verified > asset
hash=$(sha256sum asset | cut -d' ' -f1)
cat > recipe <<JS
export default thorn.build({
  name:"probe", version:"1.0.0",
  source:{url:"https://github.com/example/tools/releases/download/v1.0.0/sample",sha256:"$hash",file:"sample"},
  script:'cp sample "\$out/result"'
})
JS
cat > bin/gh <<'SH'
#!/bin/sh
echo "$1" >> "$HOME/calls"
case "$1" in
  api)
    test "$*" = 'api --hostname github.com -H Accept: application/vnd.github.raw+json repos/example/tools/contents/thorn.js?ref=1234567890123456789012345678901234567890' || exit 1
    cat "$HOME/recipe" ;;
  release)
    test "$*" = "release download v1.0.0 --repo github.com/example/tools --pattern sample --output $9" ||
      test "$*" = "release download v1.0.0 --repo github.com/example/tools --archive tar.gz --output $9" || exit 1
    cp "$HOME/asset" "$9" ;;
  *) exit 1 ;;
esac
SH
chmod +x bin/gh
if THORN_OFFLINE=1 "$cli" lock; then exit 1; fi
if THORN_OFFLINE=1 THORN_GITHUB_REPO=example/other "$cli" lock; then exit 1; fi
[[ ! -e calls ]]
"$cli" lock
if THORN_OFFLINE=1 "$cli" build; then exit 1; fi
[[ $(cat calls) == api ]]
path=$("$cli" build)
cmp asset "$path/result"
[[ $(THORN_OFFLINE=1 "$cli" build) == "$path" ]]
[[ $(cat calls) == $'api\nrelease' ]]
mv "$THORN_HOME/store" previous
rm "$THORN_HOME/sources/$hash"
echo mismatch > asset
if "$cli" build; then exit 1; fi
[[ ! -e $THORN_HOME/sources/$hash ]]
export THORN_HOME=$tmp/archive-store
rm thorn.lock
echo verified > asset
sed -i 's|releases/download/v1.0.0/sample|archive/refs/tags/v1.0.0.tar.gz|' recipe
"$cli" lock
path=$("$cli" build)
cmp asset "$path/result"
echo "private delegation passed"
