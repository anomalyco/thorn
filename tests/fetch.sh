#!/usr/bin/env bash
# Network steps fetch from a loopback server; every other step stays offline.
# The fetched output is pinned in thorn.lock, or on first use per machine.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/lib.sh
mkdir -p .cache
testdir=$(mktemp -d "$PWD/.cache/fetch.XXXXXXXX")
server=
trap '[[ -z $server ]] || kill "$server"; chmod -R u+w "$testdir"; rm -rf "$testdir"' EXIT
export THORN_HOME="$testdir/home" THORN_REGISTRY="$testdir/registry" THORN_CACHE=0
cli=$PWD/bin/thorn
mkdir -p "$THORN_REGISTRY" "$testdir/www" "$testdir/project"
echo one > "$testdir/www/data"
python3 -c '
import http.server, os, sys
os.chdir(sys.argv[1])
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), http.server.SimpleHTTPRequestHandler)
print(s.server_address[1], flush=True)
s.serve_forever()' "$testdir/www" > "$testdir/port" 2>/dev/null &
server=$!
disown "$server"
for _ in $(seq 300); do [[ -s $testdir/port ]] && break; sleep 0.1; done
port=$(<"$testdir/port")
[[ -n $port ]] || { echo 'loopback server did not start' >&2; exit 1; }
platform=linux-amd64
[[ $(uname -sm) == 'Linux aarch64' ]] && platform=linux-arm64
[[ $(uname -s) == Darwin ]] && platform=darwin-arm64
cd "$testdir/project"
recipe() {
  cat > thorn.js <<JS
const deps = thorn.build({ name: "deps", version: "$1", network: true, script: \`
  test -s "\$SSL_CERT_FILE"
  exec 3<>/dev/tcp/127.0.0.1/$port
  printf 'GET /data HTTP/1.0\\r\\n\\r\\n' >&3
  tr -d '\\r' <&3 | sed '1,/^\$/d' > "\$out/data"
\` })
export default thorn.build({ name: "app", version: "1.0.0", env: { DEPS: deps.path() }, script: \`
  cp "\$DEPS/data" "\$out/data"
  if (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null; then echo "an offline step reached the host"; exit 1; fi
\` })
JS
}
recipe 1.0.0
fails() { if "$cli" build >log 2>&1; then cat log; exit 1; fi; grep -qF "$1" log || { cat log; exit 1; }; }
out=$("$cli" build)
[[ $(<"$out/data") == one ]]
pin=$(echo "$THORN_HOME"/sources/fetch-*.pin)
[[ -s $pin ]]

# Without a lock, a machine keeps the output it fetched first.
echo two > "$testdir/www/data"
"$cli" gc --apply >/dev/null
fails "fetch output differs from the first fetch on this machine (the fetch isn't reproducible, or upstream changed)"
grep -qF "remove $pin" log
rm "$pin"
out=$("$cli" build)
[[ $(<"$out/data") == two ]]

# thorn lock fetches and records the output under a stable key.
"$cli" lock >/dev/null
jq -e '.fetches | length == 1' thorn.lock >/dev/null
key=$(jq -r '.fetches | keys[0]' thorn.lock)
[[ $key == "deps@1.0.0 $platform "* ]]
cp thorn.lock locked

# Another machine fetching different bytes fails against the lock.
export THORN_HOME="$testdir/other"
echo three > "$testdir/www/data"
fails "fetch output differs from thorn.lock (the fetch isn't reproducible, or upstream changed)"
"$cli" update --only deps >/dev/null
! cmp -s thorn.lock locked
[[ $(jq -r '.fetches | keys[0]' thorn.lock) == "$key" ]]
out=$("$cli" build)
[[ $(<"$out/data") == three ]]

# A changed step gets a new key and its old pin is pruned.
recipe 1.0.1
"$cli" lock >/dev/null
jq -e --arg prefix "deps@1.0.1 $platform " '.fetches | length == 1 and (keys[0] | startswith($prefix))' thorn.lock >/dev/null

# Fetching is never offline.
export THORN_HOME="$testdir/offline" THORN_OFFLINE=1
fails "offline: deps@1.0.1 fetches from the network"
echo 'Fetch steps passed'
