#!/usr/bin/env bash
# Build a separate application, not a test linked to the Thorn CLI.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/library.XXXXXXXX")
trap 'find "$tmp" -type d -exec chmod u+w {} +; rm -rf "$tmp"' EXIT
./build.sh --library "$tmp/thorn"
repo=$PWD
cp examples/embed/workspace.blood "$tmp/"
cp -R tests/embedding "$tmp/app"
cd "$tmp"
./thorn/build-app embedding.main consumer
mkdir -p data/mirror/{custom,.index}
echo '{"versions":["2.0.0"]}' > data/mirror/.index/custom.json
echo 'export default thorn.build({name:"custom",script:"true"})' > data/mirror/custom/default.js
git -C data/mirror init -q
git -C data/mirror add .
git -C data/mirror -c user.name=test -c user.email=test@example.org commit -qm initial
cat >data/launch.js <<'JS'
const hello = thorn.import("hello")
export default thorn.build({
  name:"launch", tools:[hello],
  script:`mkdir "$out/bin"
    cp "$(command -v hello)" "$out/bin/greet"`
})
JS
echo 'const hello = thorn.import("hello")
export default hello' >data/project.js
echo 'export default thorn.build({
  name: "bad", script: "echo build diagnostic >&2; exit 7"
})' >data/bad.js
# No Thorn in PATH, no HOME, and deliberately wrong CLI configuration.
env -i PATH=/empty THORN_HOME=invalid THORN_JOBS=99 THORN_REGISTRY=/missing \
  ./consumer "$tmp/data" >out 2>events || { cat events; exit 1; }
[[ $(cat out) == "host still running" ]]
[[ $(cat events) == $'started:hello\nstarted:bad\nstarted:launch' ]]
[[ $("$tmp/data/bin/hello") == hello ]]
# LIBRARY.md's example host builds against the same SDK.
rm -rf app
cp -R "$repo/examples/embed/app" app
./thorn/build-app demo.main demo
env -i PATH=/empty ./demo "$tmp/example" >out
grep -Eqx 'steps: [0-9]+, [0-9]+ built, hello@.*: hello' out || { cat out; exit 1; }
echo "standalone Blood host passed"
