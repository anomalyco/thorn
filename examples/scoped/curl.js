const ssl = thorn.import("./ssl.js")
export default thorn.build({ name: "curl-fixture", env: { SSL: ssl }, script: 'echo "$SSL" > "$out/backend"' })
