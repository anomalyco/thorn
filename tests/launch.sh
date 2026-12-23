#!/usr/bin/env bash
# A pinned delegate can launch without a second export or its build tools.
set -euo pipefail
cd "$(dirname "$0")/.."
cli=${THORN_BIN:-"$PWD/bin/thorn"}
tmp=$(mktemp -d "$PWD/.cache/launch.XXXXXXXX")
export tmp
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
export HOME=$tmp THORN_HOME=$tmp/home THORN_OFFLINE=1 THORN_VERBOSE=1
export THORN_REGISTRY=$tmp/reg
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$tmp/repo.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/example/app
cd "$tmp"
mkdir -p reg/app repo
git init -q repo
cat >repo/thorn.js <<'JS'
const tool = thorn.build({name:"tool",script:'echo ok > "$out/message"'})
export default thorn.build({
  name:"app", env:{ MESSAGE:tool.path("message") },
  script:`mkdir "$out/bin"
    printf '#!/bin/sh\\necho %s\\n' "$(cat "$MESSAGE")" > "$out/bin/app"
    chmod +x "$out/bin/app"`
})
JS
git -C repo add thorn.js
git -C repo -c user.name=test -c user.email=test@example.org commit -qm initial
echo "{\"description\":\"Example app\",\"homepage\":\"https://example.invalid\",\"delegate\":{\"latest\":\"github.com/example/app@commit:$(git -C repo rev-parse HEAD)\"}}" >reg/app/package.json
[[ $("$cli" run app -- app) == ok ]]
mv repo away
[[ $("$cli" run app -- app 2>log) == ok ]]
grep -q '^reuse app ' log
if grep -q '^reuse tool ' log; then exit 1; fi

# Storing the dependency's path instead of copying its content requires it at runtime.
sed 's/echo %s/cat %s/;s/"$(cat "$MESSAGE")"/"$MESSAGE"/;s/name:"app"/name:"linked"/' away/thorn.js >linked.js
[[ $("$cli" run linked.js -- app) == ok ]]
tool=$(echo "$THORN_HOME"/store/*-tool/files/out/message)
chmod u+w "$tool"
echo changed > "$tool"
# Damaged records and module trees are rebuilt or exported again.
[[ $("$cli" run linked.js -- app 2>log) == ok ]]
grep -q 'rebuilding: cache verification failed' log
app=$(echo "$THORN_HOME"/store/*-app/files/out/bin/app)
chmod u+w "$app"
echo changed >> "$app"
[[ $("$cli" run app -- app 2>log) == ok ]]
grep -q 'rebuilding: cache verification failed' log
recipe=$(echo "$THORN_HOME"/git/*/thorn.js)
chmod u+w "$recipe"
echo changed >> "$recipe"
mv away repo
"$cli" plan app 2>log
grep -q 'exporting again: damaged module tree' log
[[ $(cat "$recipe") != *changed ]]

# A named registry request caches its resolved launch by registry revision.
printf '0123456789abcdef0123456789abcdef01234567\n' >"$tmp/reg/.revision"
unset THORN_VERBOSE
export THORN_TEST_CLI=$cli
"$cli" run app -- app >out 2>err
[[ $(cat out) == ok && ! -s err ]]
[[ $(find "$THORN_HOME/launch" -name '*.json' | wc -l) == 1 ]]
"$cli" run app -- app >out 2>err
[[ $(cat out) == ok && ! -s err ]]
script -qec '"$THORN_TEST_CLI" run app -- app 2>"$tmp/tty.err"' /dev/null >"$tmp/tty.out"
[[ $(tr -d '\r' < "$tmp/tty.out") == ok && ! -s "$tmp/tty.err" ]]
script -qec '"$THORN_TEST_CLI" run app -- app' /dev/null >"$tmp/tty.all"
[[ $(tr -d '\r' < "$tmp/tty.all") == ok ]]
# A new registry revision misses the old entry and records the new launch.
printf 'abcdef0123456789abcdef0123456789abcdef01\n' >"$tmp/reg/.revision"
"$cli" run app -- app >out 2>err
[[ $(cat out) == ok && ! -s err ]]
[[ $(find "$THORN_HOME/launch" -name '*.json' | wc -l) == 2 ]]
# A damaged binary misses by stamp and falls back to the verifying build.
app=$(echo "$THORN_HOME"/store/*-app/files/out/bin/app)
chmod u+w "$app"
echo changed >> "$app"
"$cli" run app -- app >out 2>err
[[ $(cat out) == ok ]]
grep -q 'rebuilding: cache verification failed' err
"$cli" run app -- app >out 2>err
[[ $(cat out) == ok && ! -s err ]]
# A record removed by gc misses the cache and rebuilds through the normal path.
record=$(echo "$THORN_HOME"/store/*-app)
chmod -R u+w "$record"
rm -rf "$record"
"$cli" run app -- app >out 2>err
[[ $(cat out) == ok ]]
"$cli" run app -- app >out 2>err
[[ $(cat out) == ok && ! -s err ]]
echo 'warm launch passed'
