const hello = thorn.import("./binary.js")
const lib = thorn.import("./greeting.js")
export default thorn.compose({
  "bin/hello": hello.path("bin/hello"),
  "lib/libgreeting.so": lib.path("lib/libgreeting.so"),
})
