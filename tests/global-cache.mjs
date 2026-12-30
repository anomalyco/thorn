import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { createHash, generateKeyPairSync, sign } from "node:crypto"
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import test from "node:test"
import worker, { serve } from "../cache/worker.mjs"

test("only signed, exact-key, immutable cache writes; metadata and archive round trip", async () => {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519")
  const key = publicKey.export({ format: "der", type: "spki" }).subarray(-32).toString("hex")
  const id = "a".repeat(64)
  const body = "test"
  const hash = createHash("sha256").update(body).digest("hex")
  const hashes = hash + "0".repeat(64)
  const message = Buffer.from(`anomaly.thorn.cache.v1\n${id}\n${hashes}\n`)
  const meta = hashes + sign(null, message, privateKey).toString("hex")
  let item
  const bucket = {
    head: () => item,
    get: () => item,
    async put(name, stream, options) {
      assert.equal(name, `v1/${id}`)
      assert.deepEqual(options.onlyIf, { etagDoesNotMatch: "*" })
      assert.equal(options.sha256, hash)
      if (item) return null
      item = { body: await new Response(stream).text(), customMetadata: options.customMetadata }
      return item
    },
  }
  const call = (path, init) => serve(new Request(`https://example.org/thorn/cache/v1/${path}`, init), bucket, key)
  const put = (value, target = id) => call(`${target}.tar.zst`, {
    method: "PUT", body, headers: { "X-Thorn-Meta": value, "Content-Length": "4" },
  })
  assert.equal((await call(`${id}.meta`)).status, 404)
  assert.equal((await put("")).status, 403)
  assert.equal((await put(meta, "b".repeat(64))).status, 403)
  assert.equal((await put(meta.slice(0, 64) + "1" + meta.slice(65))).status, 403)
  assert.equal((await put(meta)).status, 201)
  assert.equal((await put(meta)).status, 409)
  for (const old of ["labs/thorn-cache", "thorn-cache"]) {
    const url = `https://example.org/${old}/v1/${id}.meta`
    assert.equal((await serve(new Request(url), bucket, key)).status, 404)
  }
  assert.equal(await (await call(`${id}.meta`)).text(), meta)
  assert.equal(await (await call(`${id}.tar.zst`)).text(), body)
  assert.equal((await call(`${id}.tar.zst`, { method: "DELETE" })).status, 405)
  assert.equal((await call("index.json")).status, 404)
})

test("the publisher signs only public registry recipes with pinned sources", t => {
  mkdirSync(".cache", { recursive: true })
  const dir = mkdtempSync(".cache/publish-")
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const sha = data => createHash("sha256").update(data).digest("hex")
  for (const name of ["bloodhound", "private"]) mkdirSync(`${dir}/registry/${name}`, { recursive: true })
  writeFileSync(`${dir}/registry/bloodhound/package.json`, "{}")
  writeFileSync(`${dir}/registry/private/package.json`, JSON.stringify({ delegate: {} }))
  writeFileSync(`${dir}/registry/bloodhound/default.js`, 'const seed = thorn.build({ name: "bloodhound-seed" })')
  writeFileSync(`${dir}/registry/private/default.js`, 'const seed = thorn.build({ name: "private-seed" })')
  writeFileSync(`${dir}/key.pem`, generateKeyPairSync("ed25519").privateKey.export({ format: "pem", type: "pkcs8" }))
  const publish = (name, source) => {
    const identity = { policy: "thorn:linux-v5", action: { name, archives: [], source }, inputs: [], source: "", shell: "" }
    const id = `${sha(JSON.stringify(identity))}-${name}`
    const body = JSON.stringify({ version: 3, records: [{ id, blob: "b".repeat(64), digest: "c".repeat(64), identity }] })
    writeFileSync(`${dir}/${sha(body)}.json`, body)
    writeFileSync(`${dir}/${"b".repeat(64)}.tar.zst`, "")
    const run = spawnSync(process.execPath, ["cache/publish.mjs", dir, sha(body), id, `${dir}/key.pem`, `${dir}/registry`])
    return run.stderr.toString()
  }
  const pinned = { url: "https://example.org/a.tar.gz", sha256: "d".repeat(64), local: "", git: "" }
  assert.match(publish("bloodhound", pinned), /blob digest mismatch/)
  assert.match(publish("bloodhound", { url: "", sha256: "", local: "", git: "" }), /blob digest mismatch/)
  assert.match(publish("bloodhound-seed", pinned), /blob digest mismatch/)
  for (const [name, source] of [
    ["private", pinned],
    ["missing", pinned],
    ["private-seed", pinned],
    ["bloodhound", { ...pinned, sha256: "" }],
    ["bloodhound", { ...pinned, url: "http://example.org/a.tar.gz" }],
    ["bloodhound", { ...pinned, git: "https://github.com/a/b" }],
    ["bloodhound", { ...pinned, local: "/src" }],
  ]) assert.match(publish(name, source), /potentially private/)
})

test("edge cache serves immutable hits and never caches misses", async () => {
  const id = "e".repeat(64)
  const stored = new Map()
  const cache = {
    match: async req => stored.get(req.url)?.clone(),
    put: async (req, res) => { stored.set(req.url, res) },
  }
  let reads = 0
  const misses = []
  const env = {
    CACHE: { head: async () => (reads++, reads > 1 ? { customMetadata: { meta: "m" } } : null) },
    BUILDS: { fetch: async url => misses.push(url) },
  }
  const pending = []
  const ctx = { waitUntil: p => pending.push(p) }
  const get = query => worker.fetch(new Request(`https://anoma.ly/thorn/cache/v1/${id}.meta${query}`), env, ctx, cache)
  assert.equal((await get("")).status, 404)
  await Promise.all(pending)
  assert.equal(stored.size, 0)
  assert.equal(misses.length, 1)
  assert.equal(await (await get("")).text(), "m")
  await Promise.all(pending)
  assert.equal(await (await get("?bust=1")).text(), "m")
  assert.equal(reads, 2)
  const head = await worker.fetch(new Request(`https://anoma.ly/thorn/cache/v1/${id}.meta`, { method: "HEAD" }), env, ctx, cache)
  assert.equal(head.status, 200)
  assert.equal(reads, 3)
  env.LIMIT = { limit: async () => ({ success: false }) }
  assert.equal((await get("")).status, 200)
  const other = new Request(`https://anoma.ly/thorn/cache/v1/${"f".repeat(64)}.meta`)
  assert.equal((await worker.fetch(other, env, ctx, cache)).status, 429)
  assert.equal(misses.length, 1)
})

test("named package URLs redirect to the immutable build key or 404", async () => {
  const id = "a".repeat(64)
  const bucket = {
    head: async k => (k === "pkg/jq/1.8.2/linux-amd64" || k === "pkg/jq/latest/linux-amd64")
      ? { customMetadata: { key: id } }
      : null,
  }
  const hit = await serve(new Request("https://anoma.ly/thorn/cache/v1/pkg/jq/1.8.2/linux-amd64.tar.zst"), bucket, "")
  assert.equal(hit.status, 302)
  assert.equal(hit.headers.get("Location"), `/thorn/cache/v1/${id}.tar.zst`)
  assert.equal(hit.headers.get("Cache-Control"), "public, max-age=60")
  const meta = await serve(new Request("https://anoma.ly/thorn/cache/v1/pkg/jq/latest/linux-amd64.meta", { method: "HEAD" }), bucket, "")
  assert.equal(meta.status, 302)
  assert.equal(meta.headers.get("Location"), `/thorn/cache/v1/${id}.meta`)
  const miss = await serve(new Request("https://anoma.ly/thorn/cache/v1/pkg/jq/9.9.9/linux-amd64.tar.zst"), bucket, "")
  assert.equal(miss.status, 404)
  const put = await serve(new Request("https://anoma.ly/thorn/cache/v1/pkg/jq/1.8.2/linux-amd64.tar.zst", { method: "PUT" }), bucket, "")
  assert.equal(put.status, 405)
  const bad = await serve(new Request("https://anoma.ly/thorn/cache/v1/pkg/jq/1..2/linux-amd64.tar.zst"), bucket, "")
  assert.equal(bad.status, 404)
})
