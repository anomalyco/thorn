# Source before setting a test's own variables. Tests never inherit the
# caller's Thorn configuration; THORN_BIN only selects the executable.
while IFS= read -r name; do
  [[ $name == THORN_BIN ]] || unset "$name"
done < <(compgen -e | grep '^THORN_' || true)

# An offline registry whose hello builds without downloads, for tests that
# exercise the CLI and library rather than the real catalog.
hello_registry() {
  mkdir -p "$1/hello" "$1/.index"
  cat > "$1/hello/default.js" <<'JS'
export default thorn.build({
  name: "hello",
  version: "1.0.0",
  script: `
    mkdir -p "$out/bin"
    printf '#!/bin/sh\\necho hello\\n' > "$out/bin/hello"
    chmod +x "$out/bin/hello"
  `,
})
JS
  echo '{"description":"Offline test package","homepage":"https://github.com/anomalyco/thorn","build":"source","license":"MIT"}' > "$1/hello/package.json"
  echo '{"versions":["1.0.0"],"fixed":true}' > "$1/.index/hello.json"
}