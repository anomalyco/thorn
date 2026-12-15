const postgres = thorn.import("./postgres.js")
const git = thorn.import("./git.js", {
  replace: { "./ssl.js": "./patched.js" },
})
export default thorn.compose({
  "git": git.path("git"),
  "postgres": postgres.path("postgres"),
})
