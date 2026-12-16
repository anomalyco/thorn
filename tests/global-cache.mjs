import assert from "node:assert/strict"
import { createHash, generateKeyPairSync, sign } from "node:crypto"
import test from "node:test"
import { serve } from "../cache/worker.mjs"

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
  const call = (path, init) => serve(new Request(`https://example.org/thorn-cache/v1/${path}`, init), bucket, key)
  const put = (value, target = id) => call(`${target}.tar.zst`, {
    method: "PUT", body, headers: { "X-Thorn-Meta": value, "Content-Length": "4" },
  })
  assert.equal((await call(`${id}.meta`)).status, 404)
  assert.equal((await put("")).status, 403)
  assert.equal((await put(meta, "b".repeat(64))).status, 403)
  assert.equal((await put(meta.slice(0, 64) + "1" + meta.slice(65))).status, 403)
  assert.equal((await put(meta)).status, 201)
  assert.equal((await put(meta)).status, 409)
  const old = `https://example.org/labs/thorn-cache/v1/${id}`
  assert.equal(await (await serve(new Request(old + ".meta"), bucket, key)).text(), meta)
  assert.equal((await serve(new Request(old + ".tar.zst", { method: "PUT" }), bucket, key)).status, 405)
  assert.equal(await (await call(`${id}.meta`)).text(), meta)
  assert.equal(await (await call(`${id}.tar.zst`)).text(), body)
  assert.equal((await call(`${id}.tar.zst`, { method: "DELETE" })).status, 405)
  assert.equal((await call("index.json")).status, 404)
})
