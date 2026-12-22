// Run separately from the builder. Never send the index, sources, or sibling records.
// PUBLIC_REGISTRY is an export of the reviewed public registry commit the pack was built from.
import { createHash, createPublicKey, sign } from "node:crypto"
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs"
import { join } from "node:path"

import { publicKey } from "./worker.mjs"

const sha = data => createHash("sha256").update(data).digest("hex")
const hash = /^[a-f0-9]{64}$/
const [dir, index, id, key, registry] = process.argv.slice(2)
if (!dir || !hash.test(index) || !key || !registry)
  throw Error("usage: node cache/publish.mjs DIR REVIEWED_PUBLIC_INDEX_SHA256 RECORD_ID KEY_FILE PUBLIC_REGISTRY")

const body = readFileSync(join(dir, `${index}.json`))
if (sha(body) !== index) throw Error("index digest mismatch")
const cache = JSON.parse(body)
if (cache.version !== 3) throw Error("expected portable cache v3")
const seen = new Set()
// Every build must be a public registry recipe with a pinned public download or no source.
// A recipe may declare internal builds under other names, such as go's go-seed.
const reviewed = readdirSync(registry, { withFileTypes: true })
  .filter(e => e.isDirectory() && existsSync(join(registry, e.name, "package.json")))
  .filter(e => !("delegate" in JSON.parse(readFileSync(join(registry, e.name, "package.json"), "utf8"))))
  .map(e => e.name)
const declared = new Set(reviewed.flatMap(dir => readdirSync(join(registry, dir)).filter(f => f.endsWith(".js"))
  .flatMap(f => [...readFileSync(join(registry, dir, f), "utf8").matchAll(/\bname:\s*"([a-z][a-z0-9-]*)"/g)].map(m => m[1]))))
const recipe = name => /^[a-z][a-z0-9-]*$/.test(name) && (reviewed.includes(name) || declared.has(name))
const pinned = ({ url, sha256, local, git }) => !local && !git && (!url || url.startsWith("https://") && hash.test(sha256))
for (const record of cache.records) {
  const { action, inputs, source } = record.identity
  if (!hash.test(record.blob) || !hash.test(record.digest) || !hash.test(record.id.slice(0, 64)) ||
      record.id !== `${sha(JSON.stringify(record.identity))}-${action.name}` || seen.has(record.id) ||
      inputs.some(dep => !seen.has(dep.id)) || source || !recipe(action.name) || !pinned(action.source))
    throw Error("refusing invalid or potentially private pack")
  seen.add(record.id)
}
const record = cache.records.find(r => r.id === id)
if (!record || record.identity.action.archives.length) throw Error("select one public build record")
const path = join(dir, `${record.blob}.tar.zst`)
if (statSync(path).size > 100000000) throw Error("cache object too large")
const blob = readFileSync(path)
if (sha(blob) !== record.blob) throw Error("blob digest mismatch")
const build = id.slice(0, 64)
const hashes = record.blob + record.digest
const message = Buffer.from(`anomaly.thorn.cache.v1\n${build}\n${hashes}\n`)
const pem = readFileSync(key)
const signer = createPublicKey(pem).export({ format: "der", type: "spki" })
if (signer.subarray(-32).toString("hex") !== publicKey) throw Error("not the trusted cache signer")
const meta = hashes + sign(null, message, pem).toString("hex")
const url = `https://anoma.ly/thorn/cache/v1/${build}`
const response = await fetch(`${url}.tar.zst`, {
  method: "PUT", redirect: "error", headers: { "X-Thorn-Meta": meta }, body: blob,
})
if (response.status !== 201 && response.status !== 409) throw Error(`publish: HTTP ${response.status}`)
const check = await fetch(`${url}.meta`, { redirect: "error" })
if (!check.ok || await check.text() !== meta) throw Error("published metadata missing or conflicting")
console.log(`${response.status === 201 ? "published" : "already published"} ${id}`)
