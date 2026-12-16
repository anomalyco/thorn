#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/lib.sh
tmp=$(mktemp -d "$PWD/.cache/acceptance.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
./bin/thorn run examples/project.js -- bash -eo pipefail -c '
  cd "$1"
  for app in git rg node python postgres; do
    command -v "$app"
    "$app" --version | head -1
  done
  git init -q
  echo "thorn probe" > README
  git add README
  git -c user.name=Example -c user.email=test@example.invalid commit -qm first
  git show HEAD:README | rg -q "thorn probe"
  python "$2" | node -e "console.log(JSON.parse(require(\"fs\").readFileSync(0)))"
  initdb --no-locale -D db -A trust > init.log 2>&1 || { cat init.log; exit 1; }
  echo "select 6 * 7 as result;" | postgres --single -D db postgres 2>&1 | rg -F "result = \"42\""
' -- "$tmp" "$PWD/tests/runtime.py"
echo "verified five-tool environment"
