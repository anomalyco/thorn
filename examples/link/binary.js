const cc = thorn.import("gcc")
const greeting = thorn.import("./greeting.js")

export default thorn.build({
  name: "hello-linked",
  source: "./app",
  tools: [cc],
  requires: [greeting],
  env: {
    HEADERS: greeting.dev.path("include"),
    LIBS: greeting.path("lib"),
  },
  script: `
    mkdir -p "$out/bin"
    cc hello.c -I"$HEADERS" -L"$LIBS" -Wl,-rpath,'$ORIGIN/../lib' -lgreeting -o "$out/bin/hello"
  `,
})
