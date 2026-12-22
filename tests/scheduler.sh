#!/usr/bin/env bash
# Local only. Compare intervals inside the sandboxes, not total CLI latency.
# Each task sleeps long enough that a slow sandbox start on a loaded machine
# still overlaps its sibling.
set -euo pipefail
cd "$(dirname "$0")/.."
thorn=$PWD/bin/thorn
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/scheduler.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
cd "$tmp"
export THORN_HOME=$tmp/home THORN_OFFLINE=1 THORN_CORES=2 LC_ALL=C

cat > project.js <<'JS'
function task(name) {
  return thorn.build({ name, script: 'echo "$EPOCHREALTIME" > "$out/time"; sleep 4; echo "$EPOCHREALTIME" >> "$out/time"' })
}
const a = task("alpha")
const b = task("beta")
const c = task("gamma")
export default [a, b, c, thorn.compose({a:a.path("time"), b:b.path("time"), c:c.path("time")})]
JS
"$thorn" build >roots
mapfile -t paths <roots
[[ ${#paths[@]} == 4 ]]
key=(a b c)
for i in 0 1 2; do
  cmp "${paths[i]}/time" "${paths[3]}/${key[i]}"
done
cd "${paths[3]}"
awk 'NR==FNR {a[FNR]=$1; next} {b[FNR]=$1}
     END {exit !(a[1]<b[2] && b[1]<a[2])}' a b
awk 'FNR==2 {end[NR]=$1} NR==5 {exit !($1>=end[2] || $1>=end[4])}' a b c
cd "$tmp"
THORN_CORES=1 "$thorn" build >serial
cmp roots serial

# Distinct declarations with one identity must only publish once.
cat > same.js <<'JS'
function same() { return thorn.build({name:"same", script:"sleep 1"}) }
export default [same(), same()]
JS
"$thorn" build same.js >same 2>log
[[ $(uniq <same | wc -l) == 1 && $(grep -c '^build same$' log) == 1 ]]

cat > fail.js <<'JS'
const bad = thorn.build({name:"broken", script:"echo diagnostic >&2; exit 7"})
const slow = thorn.build({name:"slow", script:"sleep 60"})
export default [thorn.compose({bad: bad.path()}), slow]
JS
if timeout 15 "$thorn" build fail.js >out 2>log; then exit 1; else [[ $? == 3 ]]; fi
grep -q diagnostic log
grep -q 'broken: build exited 7' log
if grep -q 'compose layout' log; then exit 1; fi
[[ ! -s out && -z $(ls -A "$THORN_HOME/tmp") ]]
if THORN_CORES=17 "$thorn" build 2>log; then exit 1; fi
grep -q THORN_CORES log
echo 'scheduler passed'
