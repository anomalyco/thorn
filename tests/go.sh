#!/usr/bin/env bash
# A Go module build from a verified offline module proxy, including an offline rebuild.
set -euo pipefail
cd "$(dirname "$0")/.."
cli=$PWD/bin/thorn
tmp=$(mktemp -d "$PWD/.cache/go-test.XXXXXXXX")
trap 'find "$tmp" -type d -exec chmod u+w {} + 2>/dev/null || true; rm -rf "$tmp"' EXIT
export THORN_HOME=$tmp/home HOME=$tmp THORN_CACHE=0
unset THORN_REGISTRY THORN_OFFLINE
cd "$tmp"
mkdir src
cat >src/go.mod <<'EOF'
module example.com/test

go 1.24

require github.com/davecgh/go-spew v1.1.1
EOF
cat >src/go.sum <<'EOF'
github.com/davecgh/go-spew v1.1.1 h1:vj9j/u1bqnvCEfJOwUhtlOARqs3+rkHYY13jYWTU97c=
github.com/davecgh/go-spew v1.1.1/go.mod h1:J7Y8YcW2NihsgmVo/mv3lAwl/skON4iLHjSsI+c5H38=
EOF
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
export default thorn.build({
  name: "example", version: "1.0.0", source: "./src", tools: [go], vendor: "go",
  script: `
    go build -o "$TMPDIR/example" .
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
echo 'Go vendoring passed'
