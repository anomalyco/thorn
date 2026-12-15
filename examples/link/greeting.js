const cc = thorn.import("gcc")

export default thorn.build({
  name: "greeting",
  source: "./lib",
  tools: [cc],
  outputs: ["out", "dev"],
  script: `
    mkdir -p "$out/lib" "$dev/include"
    cc -shared -fPIC greeting.c -o "$out/lib/libgreeting.so"
    cp greeting.h "$dev/include/"
  `,
})
