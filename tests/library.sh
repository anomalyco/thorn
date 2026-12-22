#!/usr/bin/env bash
# Build a separate application, not a test linked to the Thorn CLI.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/library.XXXXXXXX")
trap 'find "$tmp" -type d -exec chmod u+w {} +; rm -rf "$tmp"' EXIT
./build.sh --library "$tmp/thorn"
# Run the compiler from a copy: Blood rewrites permissions in its own std-store.
cp -a --reflink=auto "$(dirname "$(dirname "$(<"$tmp/thorn/BLOOD")")")" "$tmp/blood"
BLOOD="$tmp/blood/bin/blood"
export BLOOD
repo=$PWD
cp examples/embed/workspace.blood "$tmp/"
cp -R tests/embedding "$tmp/app"
cd "$tmp"
./thorn/build-app embedding.main consumer
source "$repo/tests/lib.sh"
hello_registry data/registry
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
echo 'export default [
  thorn.build({ name: "left", script: "echo left > $out/left" }),
  thorn.build({ name: "right", script: "echo right > $out/right" }),
]' >data/pair.js
# No Thorn in PATH, no HOME, and deliberately wrong CLI configuration.
env -i PATH=/empty THORN_HOME=invalid THORN_CORES=99 THORN_REGISTRY=/missing \
  ./consumer "$tmp/data" >out 2>events || { cat events; exit 1; }
pid=$(sed -n 's/^host //p' out)
[[ -n $pid ]]
printf 'started:%s '$pid'\n' hello bad launch >expected
head -3 events | cmp - expected
printf 'started:%s '$pid'\n' left right >expected
tail -n +4 events | sort | cmp - expected
[[ $("$tmp/data/bin/hello") == hello ]]
# Hosts reach the engine only through open().
mkdir sealed
cp app/package.blood sealed/
sed -i 's/name: "embedding"/name: "sealed"/; s/embedding.main/sealed.main/' sealed/package.blood
cat >sealed/main.blood <<'BLOOD'
namespace sealed;
fn main() -> u8 {
    let e = thorn.Engine { options: thorn.Options { home: "relative", cores: 99 } }
    0u8
}
BLOOD
sed -i 's|"app"|"app", "sealed"|' workspace.blood
if ./thorn/build-app sealed.main sealed >sealed.log 2>&1; then echo "Engine built outside open()"; exit 1; fi
grep -q 'priv struct literal' sealed.log || { cat sealed.log; exit 1; }
sed -i 's|"app", "sealed"|"app"|' workspace.blood
rm -rf sealed
# LIBRARY.md's example host builds against the same SDK; tests/embed-example.sh runs it.
rm -rf app
cp -R "$repo/examples/embed/app" app
./thorn/build-app demo.main demo
echo "standalone Blood host passed"
