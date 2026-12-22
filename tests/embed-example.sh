#!/usr/bin/env bash
# LIBRARY.md's example host builds and runs a hello package from a local registry.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/lib.sh
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/embed-example.XXXXXXXX")
trap 'find "$tmp" -type d -exec chmod u+w {} +; rm -rf "$tmp"' EXIT
mkdir -p "$tmp/registry/hello" "$tmp/registry/.index"
cat > "$tmp/registry/hello/default.js" <<'JS'
export default thorn.build({
  name: "hello",
  version: "1.0.0",
  script: `
    mkdir -p "$out/bin"
    echo '#!/bin/sh' > "$out/bin/hello"
    echo 'echo Hello, world!' >> "$out/bin/hello"
    chmod +x "$out/bin/hello"
  `,
})
JS
echo '{"description":"Offline test package","homepage":"https://github.com/anomalyco/thorn","build":"source","license":"MIT"}' > "$tmp/registry/hello/package.json"
echo '{"versions":["1.0.0"],"fixed":true}' > "$tmp/registry/.index/hello.json"
./build.sh --library "$tmp/thorn"
# Run the compiler from a copy: Blood rewrites permissions in its own std-store.
cp -a --reflink=auto "$(dirname "$(dirname "$(<"$tmp/thorn/BLOOD")")")" "$tmp/blood"
BLOOD="$tmp/blood/bin/blood"
export BLOOD
cp -R examples/embed/{app,workspace.blood} "$tmp/"
sed -i "s|home: \"\$dir/store\", bin: \"\$dir/bin\",|home: \"\$dir/store\", bin: \"\$dir/bin\", registry: \"$tmp/registry\",|" "$tmp/app/main.blood"
cd "$tmp"
./thorn/build-app demo.main demo
env -i PATH=/empty ./demo "$tmp/example" >out
grep -Eqx 'steps: [0-9]+, [0-9]+ built, hello@.*: Hello, world!' out || { cat out; exit 1; }
echo "embed example passed"
