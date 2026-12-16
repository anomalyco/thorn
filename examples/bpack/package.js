const bpack = thorn.import("bpack@0.1.0")

export default thorn.build({
  name: "bpack-image",
  source: "./context",
  tools: [bpack],
  env: { binary: bpack.path("bin/bpack") },
  script: `
    cp "$binary" bpack
    bpack build -t bpack:local -o type=oci,dest="$out/image.tar" .
  `,
})
