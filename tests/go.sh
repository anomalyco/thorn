#!/usr/bin/env bash
# go mod download in a fetch step from the Go module proxy, then an offline
# build that reads the fetched module cache in place, including an offline rebuild.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/lib.sh
cli=$PWD/bin/thorn
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/go-test.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
export THORN_HOME=$tmp/home HOME=$tmp THORN_CACHE=0
cd "$tmp"
mkdir mod src
cat >mod/go.mod <<'EOF'
module example.com/test

go 1.24

require github.com/davecgh/go-spew v1.1.1
EOF
cat >mod/go.sum <<'EOF'
github.com/davecgh/go-spew v1.1.1 h1:vj9j/u1bqnvCEfJOwUhtlOARqs3+rkHYY13jYWTU97c=
github.com/davecgh/go-spew v1.1.1/go.mod h1:J7Y8YcW2NihsgmVo/mv3lAwl/skON4iLHjSsI+c5H38=
EOF
cp mod/go.mod mod/go.sum src/
cat >src/main.go <<'EOF'
package main

import (
	"fmt"

	"github.com/davecgh/go-spew/spew"
)

func main() { fmt.Print(spew.Sdump("hi")) }
EOF
cat > thorn.js <<'JS'
const go = thorn.import("go-bin@1.27.5")
const deps = thorn.build({
  name: "example-deps", version: "1.0.0", source: "./mod", tools: [go], network: true,
  env: { GOTOOLCHAIN: "local", GOFLAGS: "-modcacherw" },
  script: 'GOMODCACHE="$out" go mod download',
})
export default thorn.build({
  name: "example", version: "1.0.0", source: "./src", tools: [go], env: { DEPS: deps.path(), GOTOOLCHAIN: "local" },
  script: `
    GOMODCACHE="$DEPS" GOPROXY=off go build -o "$TMPDIR/example" .
    "$TMPDIR/example" > "$out/result"
  `,
})
JS
out=$("$cli" build thorn.js)
grep -q 'hi' "$out/result"
export THORN_OFFLINE=1
touch src/rebuild
out=$("$cli" build thorn.js)
grep -q 'hi' "$out/result"
echo 'Go fetch passed'
