const cc = thorn.import("gcc")
export default thorn.build({
  name: "hello-c",
  source: "./src",
  tools: [cc],
  script: 'mkdir -p "$out/bin" && cc hello.c -o "$out/bin/hello"',
})
