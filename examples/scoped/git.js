const curl = thorn.import("./curl.js")
export default thorn.build({ name: "git-fixture", env: { SSL: curl.path("backend") }, script: 'cp "$SSL" "$out/git"' })
