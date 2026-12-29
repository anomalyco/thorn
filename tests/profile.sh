#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
cli=$PWD/bin/thorn
tmp=$(mktemp -d "$PWD/.cache/profile.XXXXXXXX")
trap 'chmod -R u+rwX "$tmp"; rm -rf "$tmp"' EXIT
export HOME=$tmp THORN_HOME=$tmp/data THORN_REGISTRY=$tmp/registry
export PATH="$HOME/.local/bin:$PATH" THORN_OFFLINE=1
mkdir -p "$THORN_REGISTRY"/{probe,other} "$HOME/.local/bin"
cd "$tmp"
if "$cli" rollback; then exit 1; fi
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
# A link left by a process killed before its profile exchange is swept later.
ln -s "$THORN_HOME/profile/bin/ghost" .local/bin/ghost
"$cli" uninstall probe
[[ ! -L .local/bin/probe && ! -L .local/bin/ghost && $(other) == 2.0.0 ]]
rm .local/bin/other
echo replaced > .local/bin/other
"$cli" uninstall other
[[ $(cat .local/bin/other) == replaced && -z $("$cli" list) ]]

# A rollback can restore an uninstall, but never overwrite a user's replacement.
if "$cli" rollback; then exit 1; fi
[[ $(cat .local/bin/other) == replaced && -z $("$cli" list) ]]
rm .local/bin/other
"$cli" rollback
[[ $(other) == 2.0.0 ]]
"$cli" rollback
[[ -z $("$cli" list) && ! -L .local/bin/other ]]

mkdir project
cd project
cat > thorn.js <<'JS'
const probe = thorn.import("probe")
const local = thorn.build({
  name: "localtool",
  script: `mkdir -p "$out/bin"; printf '#!/bin/sh\\necho local\\n' > "$out/bin/localtool"; chmod +x "$out/bin/localtool"`,
})
export default [local, probe]
JS
if "$cli" sync; then exit 1; fi
if "$cli" sync probe; then exit 1; fi
"$cli" lock
cp thorn.lock saved
echo '{"versions":["1.0.0","3.0.0"]}' > "$THORN_REGISTRY/.index/probe.json"
"$cli" install probe@1 other@2.0.0
ln -s nowhere "$HOME/.local/bin/localtool"
if "$cli" sync; then exit 1; fi
[[ $(probe) == 1.0.0 && $(other) == 2.0.0 && $(readlink "$HOME/.local/bin/localtool") == nowhere ]]
rm "$HOME/.local/bin/localtool"
"$cli" sync
[[ $(probe) == 2.0.0 && $(localtool) == local && ! -L $HOME/.local/bin/other && ! -L $HOME/.local/bin/old ]]
[[ $("$cli" list) == $'localtool\nprobe@2.0.0' ]]
rm "$HOME/.local/bin/localtool"
"$cli" sync thorn.js
[[ $(localtool) == local ]]
cmp saved thorn.lock

# Rollback is independent of project files and must unwind a partial link set.
rm thorn.lock thorn.js
ln -s nowhere "$HOME/.local/bin/other"
if "$cli" rollback; then exit 1; fi
[[ $(probe) == 2.0.0 && ! -L $HOME/.local/bin/old && $(readlink "$HOME/.local/bin/other") == nowhere ]]
rm "$HOME/.local/bin/other"
"$cli" rollback
[[ $(probe) == 1.0.0 && $(old) == 1.0.0 && $(other) == 2.0.0 && ! -L $HOME/.local/bin/localtool ]]
"$cli" rollback
[[ $(probe) == 2.0.0 && $(localtool) == local && ! -L $HOME/.local/bin/other ]]
# A damaged previous store entry must never become active.
out=$(readlink "$THORN_HOME/profile/previous/outputs/probe")
chmod u+w "$out/bin/probe"
echo broken > "$out/bin/probe"
if "$cli" rollback; then exit 1; fi
[[ $(probe) == 2.0.0 && $(localtool) == local ]]
# An unreadable profile command link fails uninstall instead of leaving a dead link behind.
# Linux aarch64 has no readlink(2) syscall; glibc calls readlinkat(2) instead.
readlink_sc=readlink
[[ $(uname -m) == aarch64 ]] && readlink_sc=readlinkat
if [[ $(uname -s) == Linux ]] && command -v strace >/dev/null && strace -qq -o /dev/null -e "trace=$readlink_sc" true 2>/dev/null; then
  cp -a "$THORN_HOME" "$tmp/keep-data"
  cp -a "$HOME/.local/bin" "$tmp/keep-bin"
  strace -qq -o "$tmp/trace" -e "trace=$readlink_sc" "$cli" uninstall probe >/dev/null
  n=$(grep "^$readlink_sc(" "$tmp/trace" | grep -n '/data/tmp/run-[^"]*/profile/bin/probe"' | head -1 | cut -d: -f1)
  [[ -n $n ]]
  chmod -R u+w "$THORN_HOME"
  rm -rf "$THORN_HOME" "$HOME/.local/bin"
  mv "$tmp/keep-data" "$THORN_HOME"
  mv "$tmp/keep-bin" "$HOME/.local/bin"
  if strace -qq -o /dev/null -e "trace=$readlink_sc" -e "inject=$readlink_sc:error=EIO:when=$n" "$cli" uninstall probe 2>"$tmp/error"; then exit 1; fi
  grep -q 'cannot read link:' "$tmp/error"
  [[ $(probe) == 2.0.0 && $("$cli" list) == $'localtool\nprobe@2.0.0' ]]
fi

# Cleanup failures in bin after the profile switch warn instead of failing (#10).
if [[ $(id -u) -ne 0 ]]; then
  "$cli" install other@2.0.0
  [[ $("$cli" list) == $'localtool\nother@2.0.0\nprobe@2.0.0' ]]
  chmod 555 "$HOME/.local/bin"
  "$cli" rollback 2>warn.log
  [[ $("$cli" list) == $'localtool\nprobe@2.0.0' && -L $HOME/.local/bin/other ]]
  grep -q '^thorn: ' warn.log
  # Rolling back again restores other while its owned link is still in place.
  "$cli" rollback
  [[ $("$cli" list) == $'localtool\nother@2.0.0\nprobe@2.0.0' ]]
  "$cli" uninstall other 2>warn.log
  [[ $("$cli" list) == $'localtool\nprobe@2.0.0' && -L $HOME/.local/bin/other ]]
  grep -q '^thorn: ' warn.log
  # An unreadable bin directory also warns without failing after the switch.
  chmod 111 "$HOME/.local/bin"
  "$cli" uninstall localtool 2>warn.log
  chmod 755 "$HOME/.local/bin"
  [[ $("$cli" list) == probe@2.0.0 && -L $HOME/.local/bin/localtool ]]
  grep -q "cannot list $HOME/.local/bin" warn.log
  # A later profile change sweeps the stale owned links once bin is writable.
  "$cli" uninstall probe
  [[ -z $("$cli" list) && ! -L $HOME/.local/bin/other && ! -L $HOME/.local/bin/localtool && ! -L $HOME/.local/bin/probe ]]
fi
echo 'user profile passed'
