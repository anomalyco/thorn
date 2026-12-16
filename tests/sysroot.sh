#!/usr/bin/env bash
# A built tool can supply headers and transitive dependencies without leaking
# the compiler or other build-only inputs into its consumer's sysroot.
set -euo pipefail
cd "$(dirname "$0")/.."
cli=$PWD/bin/thorn
tmp=$(mktemp -d "$PWD/.cache/sysroot.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
cd "$tmp"
export THORN_HOME=$tmp/home THORN_OFFLINE=1
cat > project.js <<'JS'
const compiler = thorn.build({
  name: "compiler", sysroot: true,
  script: 'echo build-only > "$out/compiler"',
})
const supportSpec = {
  name: "support", sysroot: true,
  script: 'echo dependency > "$out/support"',
}
const support = thorn.build(supportSpec)
const duplicate = thorn.build(supportSpec)
const library = thorn.build({
  name: "library", tools: [compiler], requires: [support], sysroot: true,
  script: 'test -f /usr/compiler && echo header > "$out/header"',
})
export default thorn.build({
  name: "consumer", tools: [library, duplicate],
  script: 'test ! -f /usr/compiler && cat /usr/header /usr/support > "$out/result"',
})
JS
out=$("$cli" build)
[[ $(cat "$out/result") == $'header\ndependency' ]]
echo 'source sysroot passed'
