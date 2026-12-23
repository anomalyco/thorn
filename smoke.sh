#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
source tests/lib.sh
export THORN_HOME HOME
mkdir -p .cache
THORN_HOME=$(mktemp -d "$PWD/.cache/smoke.XXXXXXXX")
HOME=$THORN_HOME/home
listener=
trap '[[ -z $listener ]] || kill "$listener"; chmod -R u+w "$THORN_HOME"; rm -rf "$THORN_HOME"' EXIT
fail() { echo "expected failure: $*" >&2; exit 1; }
plan=$(./bin/thorn plan hello --json)
jq -e '.steps[.roots[0]].action | .name=="hello" and (.script|contains("$out"))' <<<"$plan" >/dev/null
cat > "$THORN_HOME/test.js" <<'JS'
export default thorn.build({
  name: "test",
  env: { MESSAGE: "isolated test" },
  script: `
    test ! -e HOST_FILE
    test ! -e /etc/os-release
    test -z "$THORN_HOME"
    echo "$MESSAGE" > "$out/value"
  `,
})
JS
sed -i "s|HOST_FILE|$PWD/smoke.sh|" "$THORN_HOME/test.js"
old=$(./bin/thorn build "$THORN_HOME/test.js")
[[ $(cat "$old/value") == 'isolated test' ]]
[[ $(./bin/thorn build "$THORN_HOME/test.js") == "$old" ]]
sed -i 's/isolated test/changed/' "$THORN_HOME/test.js"
new=$(./bin/thorn build "$THORN_HOME/test.js")
[[ $old != "$new" && $(cat "$new/value") == changed ]]
chmod u+w "$new/value"
echo broken > "$new/value"
# A damaged record is rebuilt in place.
[[ $(./bin/thorn build "$THORN_HOME/test.js" 2>"$THORN_HOME/error") == "$new" && $(cat "$new/value") == changed ]]
grep -q 'rebuilding: cache verification failed' "$THORN_HOME/error"
echo 'export default thorn.build({name:"fail",script:"echo partial > $out/value; exit 42"})' > "$THORN_HOME/fail.js"
if ./bin/thorn build "$THORN_HOME/fail.js" 2>"$THORN_HOME/error";then fail partial;fi
[[ -z $(ls -A "$THORN_HOME/tmp") ]]
[[ -z $(find "$THORN_HOME/store" -name '*-fail') ]]
# A build reaches neither the host's loopback listener nor an external address.
python3 - "$THORN_HOME/port" <<'PY' &
import socket, sys
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen(8)
open(sys.argv[1], "w").write(str(s.getsockname()[1]))
while True: s.accept()[0].close()
PY
listener=$!
while [[ ! -s $THORN_HOME/port ]]; do sleep 0.1; done
port=$(cat "$THORN_HOME/port")
# The same probe connects outside the sandbox.
"$THORN_HOME"/runtime/*/bin/bash -c "exec 3<>/dev/tcp/127.0.0.1/$port"
cat > "$THORN_HOME/network.js" <<JS
export default thorn.build({
  name: "network",
  script: \`
    if (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null; then exit 1; fi
    if (exec 3<>/dev/tcp/1.1.1.1/443) 2>/dev/null; then exit 1; fi
    touch "\$out/isolated"
  \`,
})
JS
[[ -e $(./bin/thorn build "$THORN_HOME/network.js")/isolated ]]
# Outputs and env entries can't replace the sandbox's own variables.
echo 'export default thorn.build({name:"reserved",outputs:["out","PATH"],script:"true"})' > "$THORN_HOME/reserved.js"
if ./bin/thorn plan "$THORN_HOME/reserved.js" 2>"$THORN_HOME/error";then fail reserved-output;fi
grep -q 'output name PATH is reserved' "$THORN_HOME/error"
echo 'export default thorn.build({name:"reserved",env:{HOME:"/"},script:"true"})' > "$THORN_HOME/reserved.js"
if ./bin/thorn plan "$THORN_HOME/reserved.js" 2>"$THORN_HOME/error";then fail reserved-env;fi
grep -q 'variable HOME is reserved' "$THORN_HOME/error"
echo 'const b = thorn.import("./b.js")' > "$THORN_HOME/a.js"
echo 'const a = thorn.import("./a.js")' > "$THORN_HOME/b.js"
echo 'export default b' >> "$THORN_HOME/a.js"
echo 'export default a' >> "$THORN_HOME/b.js"
if ./bin/thorn plan "$THORN_HOME/a.js" 2>"$THORN_HOME/error";then fail cycle;fi
grep -q 'import cycle' "$THORN_HOME/error"
echo 'export default thorn.build({ name: "clock", script: String(Date.now()) })' > "$THORN_HOME/time.js"
if ./bin/thorn plan "$THORN_HOME/time.js" 2>"$THORN_HOME/error";then fail clock;fi
grep -q 'no clock' "$THORN_HOME/error"
# Build the same binary against two explicitly selected runtime layouts.
cp -r examples/link "$THORN_HOME/link"
# Use the compiler seed so the smoke test does not build GCC from source.
sed -i 's/thorn.import("gcc")/thorn.import("gcc-bootstrap")/' "$THORN_HOME"/link/{binary.js,greeting.js}
layout=$(./bin/thorn build "$THORN_HOME/link/package.js")
[[ $("$layout/bin/hello") == 'hello from thorn' ]]
cat > "$THORN_HOME/link/v2.js" <<'JS'
const cc = thorn.import("gcc-bootstrap")
export default thorn.build({
  name: "next",
  tools: [cc],
  script: `mkdir -p "$out/lib"
  echo 'const char *greeting(void){return "second";}' | cc -x c -fPIC -shared - -o "$out/lib/libgreeting.so"`,
})
JS
sed -i 's|./greeting.js|./v2.js|' "$THORN_HOME/link/package.js"
second=$(./bin/thorn build "$THORN_HOME/link/package.js")
cmp "$layout/bin/hello" "$second/bin/hello"
[[ $("$second/bin/hello") == second && $("$layout/bin/hello") == 'hello from thorn' ]]
# A scoped import must not modify its sibling.
scoped=$(./bin/thorn build examples/scoped/project.js)
[[ $(cat "$scoped/git") == patched && $(cat "$scoped/postgres") == original ]]
# A lock survives upstream movement, and a deliberate update changes the pin.
repo="$THORN_HOME/upstream.git"
git init -qb main "$repo"
commit_version() {
  echo "export default \"$1\"" > "$repo/version.js"
  git -C "$repo" add version.js
  git -C "$repo" -c user.name=Fixture -c user.email=test@example.invalid commit -qm "$1"
}
commit_version before
mkdir "$THORN_HOME/project"
entry="$THORN_HOME/project/project.js"
echo "const release = thorn.import(\"file://$repo/version.js@main\")" > "$entry"
echo 'export default thorn.build({name:"example",script:"echo " + release + " > $out/value"})' >> "$entry"
if ./bin/thorn plan "$entry" 2>"$THORN_HOME/error"; then fail unlocked;fi
grep -q 'unlocked import' "$THORN_HOME/error"
./bin/thorn lock "$entry"
commit_version after
one=$(THORN_OFFLINE=1 ./bin/thorn build "$entry")
[[ $(cat "$one/value") == before ]]
./bin/thorn update "$entry"
two=$(./bin/thorn build "$entry")
[[ $(cat "$two/value") == after && $(cat "$one/value") == before ]]
# New graph members do not perturb existing build IDs. A restored cache needs no compiler.
cat > "$THORN_HOME/link/project.js" <<'JS'
const other = thorn.import("./v2.js")
const hello = thorn.import("./package.js")
export default [other, hello]
JS
last=$(./bin/thorn build "$THORN_HOME/link/project.js" | tail -1)
[[ $last == "$second" ]]
pin=$(./bin/thorn pack "$THORN_HOME/dist" "$THORN_HOME/link/package.js")
mv "$THORN_HOME/store" "$THORN_HOME/before"
if ./bin/thorn restore "$THORN_HOME/dist" "$(printf '0%.0s' {1..64})" 2>"$THORN_HOME/error";then fail invalid-index;fi
./bin/thorn restore "$THORN_HOME/dist" "$pin"
THORN_OFFLINE=1 ./bin/thorn run "$THORN_HOME/link/package.js" -- hello >"$THORN_HOME/restored" 2>"$THORN_HOME/reuse"
[[ $(cat "$THORN_HOME/restored") == second ]]
if grep -q '^build ' "$THORN_HOME/reuse"; then fail cache-miss;fi
[[ ! -s "$THORN_HOME/reuse" ]]

# An output has no implicit command priority.
cat > "$THORN_HOME/collision.js" <<'JS'
const make = (name) => thorn.build({name, script:'mkdir -p "$out/bin"; touch "$out/bin/cmd"; chmod +x "$out/bin/cmd"'})
export default [make("a"), make("b")]
JS
if ./bin/thorn run "$THORN_HOME/collision.js" -- cmd 2>"$THORN_HOME/error";then fail shadow;fi
grep -q "ambiguous command" "$THORN_HOME/error"
# A raw program receives a literal argv and no shell.
cat > "$THORN_HOME/raw.js" <<'JS'
const cc = thorn.import("gcc-bootstrap")
const writer = thorn.build({
  name: "writer",
  tools: [cc],
  script: `cc -static -x c -o "$out/write" - <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (argc != 2 || !access("/bin/sh", F_OK) || chdir(getenv("out"))) return 2;
    FILE *f=fopen("value", "w");
    if(!f) return 1;
    fputs(argv[1], f);
    return fclose(f);
}
C`,
})
export default thorn.build({ name: "raw", run: [writer.path("write"), "a $literal argument"] })
JS
out=$(./bin/thorn build "$THORN_HOME/raw.js")
[[ $(cat "$out/value") == 'a $literal argument' ]]
# Configured imports are independent even when the same file is also a dependency.
cat > "$THORN_HOME/base.js" <<'JS'
export default thorn.config.flag ?? "default"
JS
cat > "$THORN_HOME/variant.js" <<'JS'
const dep = thorn.import("./base.js")
const flag = thorn.config.flag ?? "default"
export default thorn.build({
  name: "variant",
  env: { VALUE: String(flag) + "/" + dep },
  script: 'echo "$VALUE" > "$out/value"',
})
JS
cat > "$THORN_HOME/variants.js" <<'JS'
const a = thorn.import("./variant.js")
const b = thorn.import("./variant.js", { config: { flag: false } })
const c = thorn.import("./variant.js", { config: { flag: "custom" } })
export default thorn.compose({ a: a.path("value"), b: b.path("value"), c: c.path("value") })
JS
variants=$(./bin/thorn build "$THORN_HOME/variants.js")
[[ $(cat "$variants/a") == default/default && $(cat "$variants/b") == false/default && $(cat "$variants/c") == custom/default ]]
echo 'smoke tests passed'
