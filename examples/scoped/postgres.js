const ssl = thorn.import("./ssl.js")
export default thorn.build({ name: "postgres-fixture", env: { SSL: ssl }, script: 'echo "$SSL" > "$out/postgres"' })
