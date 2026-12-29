#!/usr/bin/env bash
# thorn.lock covers every supported platform, holds only what the project uses and diffs stably.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .cache
testdir=$(mktemp -d "$PWD/.cache/lock.XXXXXXXX")
trap 'chmod -R u+rwX "$testdir"; rm -rf "$testdir"' EXIT
export THORN_HOME="$testdir/home" THORN_REGISTRY="$testdir/registry" THORN_OFFLINE=1
cli=$PWD/bin/thorn
mkdir -p "$THORN_HOME/sources" "$THORN_REGISTRY"/{probe,other,dep,linuxonly,sneaky} "$testdir/project"
sha() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }
# Seed source_pin's cache so per-platform archives resolve without a network.
seed() {
  local key
  key=$(printf '["%s",""]' "$1" | sha)
  printf '%s' "$(printf '%s' "$1" | sha)" > "$THORN_HOME/sources/$key.pin"
}
for name in probe other; do
  for platform in linux darwin; do seed "https://example.invalid/$name-$platform.tar.gz"; done
  cat > "$THORN_REGISTRY/$name/default.js" <<JS
const dep = thorn.import("dep")
export default thorn.build({
  name: "$name", version: thorn.version, tools: [dep],
  source: "https://example.invalid/$name-" + (thorn.platform === "linux-amd64" ? "linux" : "darwin") + ".tar.gz",
  script: "true",
})
JS
done
cat > "$THORN_REGISTRY/dep/default.js" <<'JS'
export default thorn.build({ name: "dep", script: "true" })
JS
cat > "$THORN_REGISTRY/linuxonly/default.js" <<'JS'
if (!thorn.platform.startsWith("linux-")) throw new Error("linux only")
export default thorn.build({ name: "linuxonly", script: "true" })
JS
cat > "$THORN_REGISTRY/sneaky/default.js" <<JS
const repo = thorn.import("file://$testdir/repo.git")
export default repo
JS
cd "$testdir/project"
cat > project.js <<'JS'
const probe = thorn.import("probe@1")
const other = thorn.import("other")
export default [probe, other]
JS
"$cli" lock
for name in probe other; do
  for platform in linux darwin; do
    jq -e --arg url "https://example.invalid/$name-$platform.tar.gz" '.sources[$url]' thorn.lock >/dev/null
  done
done
# Registry recipes pin their own imports apart from the project's.
jq -e '.version == 1 and (.packages | has("root:dep") | not) and
  ([.packages | keys[] | select(startswith("registry:") and endswith(":dep"))] | length) == 2' thorn.lock >/dev/null
# Both scopes resolve the same recipe version, so it is one module and one step.
"$cli" plan --json | jq -e '[.steps[] | select(.action.name == "dep")] | length == 1' >/dev/null
for section in imports packages sources; do
  jq -e --arg s "$section" '(.[$s] // {}) | keys_unsorted == keys' thorn.lock >/dev/null
done
# A lock written on one platform replays on the other without the source cache.
for platform in linux-amd64 darwin-arm64; do
  THORN_HOME="$testdir/clean" "$cli" plan --platform "$platform" >/dev/null
done
# Locks from before registry scopes pinned registry imports as root and still replay.
cp thorn.lock saved
jq '.packages |= (with_entries(select(.key | startswith("registry:") | not)) + {"root:dep": (to_entries | map(select(.key | endswith(":dep"))) | .[0].value)})' saved > thorn.lock
"$cli" plan >/dev/null
cp saved thorn.lock
# Import order does not reorder the lock.
cat > project.js <<'JS'
const other = thorn.import("other")
const probe = thorn.import("probe@1")
export default [probe, other]
JS
"$cli" lock
cmp saved thorn.lock
# Removed and changed imports leave no stale entries behind.
cat > project.js <<'JS'
const probe = thorn.import("probe@2")
export default [probe]
JS
"$cli" lock
jq -e '(.packages | has("root:probe@1") or has("root:other") | not) and .packages["root:probe@2"] and
  (.sources | keys) == ["https://example.invalid/probe-darwin.tar.gz","https://example.invalid/probe-linux.tar.gz"]' thorn.lock >/dev/null
# A recipe that rejects a platform still locks the others.
# Only a Linux host can lock a recipe that rejects the other platform.
if [[ $(uname -s) == Linux ]]; then
  cat > project.js <<'JS'
  const tool = thorn.import("linuxonly")
  export default [tool]
JS
  "$cli" lock 2>error
  grep -q 'does not cover darwin-arm64' error
  jq -e '.packages["root:linuxonly"]' thorn.lock >/dev/null
fi
# A registry recipe may not pull in a local repository.
cat > project.js <<'JS'
const s = thorn.import("sneaky")
export default s
JS
if "$cli" lock 2>error; then exit 1; fi
grep -q 'transitive local git repository not allowed' error
# Malformed and future locks name the project's lock file.
cp saved thorn.lock
perl -pi -e 's/"version": *1/"version": 2/' thorn.lock
if "$cli" plan 2>error; then exit 1; fi
grep -q "unsupported lock version in $testdir/project/thorn.lock" error
echo broken > thorn.lock
if "$cli" plan 2>error; then exit 1; fi
grep -q "invalid JSON in $testdir/project/thorn.lock" error
# An unreadable index directory fails instead of being treated as a missing index.
if [[ $(id -u) != 0 ]]; then
  mkdir -p "$THORN_REGISTRY/.index"
  echo '{"versions":["1.0.0","2.0.0"]}' > "$THORN_REGISTRY/.index/probe.json"
  rm -f thorn.lock
  echo 'export default thorn.import("probe@2")' > project.js
  chmod 000 "$THORN_REGISTRY/.index"
  if "$cli" lock 2>error; then exit 1; fi
  [[ ! -e thorn.lock ]]
  grep -q "cannot check $THORN_REGISTRY/.index/probe.json" error
  chmod 755 "$THORN_REGISTRY/.index"
  "$cli" lock
  jq -e '.packages["root:probe@2"].version == "2.0.0"' thorn.lock >/dev/null
fi
# A failed lock replacement leaves no temporary file behind.
if [[ $(uname -s) == Linux ]] && command -v unshare >/dev/null &&
  unshare -rm sh -c 'mount --bind "$1" "$1"' _ saved 2>/dev/null; then
  mkdir -p "$testdir/busy"
  (
    cd "$testdir/busy"
    cat > project.js <<'JS'
const dep = thorn.import("dep")
export default [dep]
JS
    "$cli" lock
    cp thorn.lock "$testdir/busy.lock"
    for cmd in lock update; do
      if unshare -rm sh -c 'mount --bind thorn.lock thorn.lock && exec "$1" "$2"' _ "$cli" "$cmd" 2>"$testdir/busy.err"; then
        exit 1
      fi
      grep -q "cannot write $testdir/busy/thorn.lock" "$testdir/busy.err"
      cmp "$testdir/busy.lock" thorn.lock
      [[ $(ls -A | LC_ALL=C sort | tr '\n' ' ') == "project.js thorn.lock " ]]
    done
  )
fi
echo 'lock passed'
