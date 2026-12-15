const builder = "linux-amd64"
const go = thorn.import("go", { platform: builder })

export default thorn.build({
  name: "generator-demo",
  source: "./src",
  tools: [go],
  runsOn: builder,
  env: { GOROOT: go.path(), GOTOOLCHAIN: "local", GOPROXY: "off", ARCH: { "linux-amd64": "amd64", "linux-arm64": "arm64" }[thorn.platform] },
  script: `
    mkdir -p "$out/bin"
    go run gen.go > message.go
    GOOS=linux GOARCH="$ARCH" CGO_ENABLED=0 go build -trimpath -o "$out/bin/demo" main.go message.go
  `,
})
