#!/usr/bin/env bash
# LIBRARY.md's example host builds and runs the real hello from the embedded registry.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/lib.sh
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/embed-example.XXXXXXXX")
trap 'find "$tmp" -type d -exec chmod u+w {} +; rm -rf "$tmp"' EXIT
./build.sh --library "$tmp/thorn"
cp -R examples/embed/{app,workspace.blood} "$tmp/"
cd "$tmp"
./thorn/build-app demo.main demo
env -i PATH=/empty ./demo "$tmp/example" >out
grep -Eqx 'steps: [0-9]+, [0-9]+ built, hello@.*: Hello, world!' out || { cat out; exit 1; }
echo "embed example passed"