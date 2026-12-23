import assert from "node:assert/strict"
import { createHash, generateKeyPairSync, verify } from "node:crypto"
import { readFileSync } from "node:fs"
import test from "node:test"
import {
  approved,
  claim,
  cooldown,
  createSha256,
  encodeSubmitFrame,
  enqueue,
  fail,
  handleRequest,
  heartbeat,
  leaseTtl,
  limit,
  maxAttempts,
  publish,
  SUBMIT_CONTENT_TYPE,
  verifyToken,
} from "../cache/demand/jobs.mjs"
import { serve } from "../cache/worker.mjs"

const key = "a".repeat(64)
const key2 = "b".repeat(64)
const digest = bytes => createHash("sha256").update(bytes).digest("hex")
const TOKEN = "test-builder-token-super-secret"

globalThis.FixedLengthStream = class extends TransformStream {
  constructor(size) {
    super()
    this.size = size
  }
}
console.error = () => {}

function storage() {
  const map = new Map()
  let tx = Promise.resolve()
  const api = {
    map,
    transaction(fn) {
      return (tx = tx.then(() => fn(api)))
    },
    get: async k => map.get(k),
    put: async (k, v) => {
      if (typeof k === "object") {
        for (const [fk, fv] of Object.entries(k)) map.set(fk, fv)
      } else {
        map.set(k, v)
      }
    },
    delete: async k => map.delete(k),
    list: async ({ prefix = "" } = {}) => {
      const out = new Map()
      for (const [k, v] of map.entries()) {
        if (k.startsWith(prefix)) out.set(k, v)
      }
      return out
    },
  }
  return api
}

function r2() {
  const objects = {}
  return {
    objects,
    head: async k => objects[k] ?? null,
    get: async k => (objects[k] ? { ...objects[k], body: new Response(objects[k].bytes).body } : null),
    async put(k, body, options) {
      if (!k.startsWith("v1/")) return (objects[k] = JSON.parse(body))
      const bytes = new Uint8Array(await new Response(body).arrayBuffer())
      if (options?.sha256 && digest(bytes) !== options.sha256) {
        throw Error("R2 sha256 mismatch")
      }
      if (options?.onlyIf?.etagDoesNotMatch === "*" && objects[k]) return null
      return (objects[k] = { bytes, options, customMetadata: options?.customMetadata })
    },
  }
}

function built(k = key, spec = "rg@1.0.0", archiveBytes = Buffer.from("archive")) {
  const blob = digest(archiveBytes)
  const tree = digest("tree")
  const name = spec.split("@")[0]
  const record = { id: `${k}-${name}`, digest: tree, blob }
  const plan = `{"spec":"${spec}"}`
  const index = JSON.stringify({ version: 3, records: [{ id: `${k}-tool`, digest: tree, blob }, record] })
  return {
    entry: { spec, plan: digest(plan) },
    record,
    plan,
    index,
    indexHash: digest(index),
    archiveBytes,
  }
}

const { publicKey, privateKey } = generateKeyPairSync("ed25519")
const secret = privateKey.export({ format: "der", type: "pkcs8" }).toString("base64")

test("only metadata reads signal demand, and only approved keys can enqueue", async () => {
  const seen = []
  const bucket = { head() {}, get() {} }
  for (const [path, method] of [["meta", "GET"], ["meta", "HEAD"], ["tar.zst", "GET"]]) {
    const req = new Request(`https://anoma.ly/thorn/cache/v1/${key}.${path}`, { method })
    assert.equal((await serve(req, bucket, "", id => seen.push(id))).status, 404)
  }
  assert.deepEqual(seen, [key])
  assert.equal(approved({ [key]: {} }, key), true)
  assert.equal(approved({}, key), false)
  assert.equal(approved({}, "constructor"), false)
})

test("pure-JS incremental SHA-256 matches node:crypto across edge sizes and chunking", () => {
  for (const len of [0, 1, 55, 56, 63, 64, 65, 127, 128, 129, 1024, 65537]) {
    const data = Buffer.alloc(len)
    for (let i = 0; i < len; i++) data[i] = (i * 31 + 7) & 0xff
    const expected = digest(data)
    const h = createSha256()
    // Feed in awkward chunk sizes (17 bytes) to test internal buffering.
    for (let off = 0; off < data.length; off += 17) {
      h.update(data.subarray(off, Math.min(off + 17, data.length)))
    }
    assert.equal(h.digestHex(), expected, `mismatch for len=${len}`)
  }
})

test("verifyToken enforces constant-time Bearer token check and fails closed", async () => {
  assert.equal(await verifyToken(`Bearer ${TOKEN}`, TOKEN), true)
  assert.equal(await verifyToken(`Bearer ${TOKEN}x`, TOKEN), false)
  assert.equal(await verifyToken("Bearer wrong", TOKEN), false)
  assert.equal(await verifyToken(TOKEN, TOKEN), false)
  assert.equal(await verifyToken(null, TOKEN), false)
  assert.equal(await verifyToken("Bearer ", ""), false)
  assert.equal(await verifyToken(`Bearer ${TOKEN}`, undefined), false)
})

test("enqueue deduplicates concurrent misses, skips published keys, and respects cooldown", async () => {
  const db = storage()
  const bucket = r2()
  const catalog = { [key]: built(key).entry, [key2]: built(key2).entry }

  const results = await Promise.all(Array.from({ length: 50 }, () => enqueue({ storage: db, bucket, catalog, key, now: 100 })))
  assert.equal(results.filter(Boolean).length, 1)
  assert.equal(bucket.objects[`jobs/${key}`].state, "queued")

  // Already published key does not enqueue.
  bucket.objects[`v1/${key2}`] = { bytes: Buffer.from("x"), customMetadata: { meta: "m" } }
  assert.equal(await enqueue({ storage: db, bucket, catalog, key: key2, now: 100 }), false)

  // Failed key in cooldown does not re-enqueue until cooldown expires.
  await fail({ storage: db, bucket, catalog, key, error: "broken", log: "err", now: 1000 })
  assert.equal(await enqueue({ storage: db, bucket, catalog, key, now: 1000 + cooldown - 1 }), false)
  assert.equal(await enqueue({ storage: db, bucket, catalog, key, now: 1000 + cooldown + 1 }), true)
})

test("claim leases FIFO, re-queues expired leases up to maxAttempts, and skips existing R2 objects", async () => {
  const db = storage()
  const bucket = r2()
  const catalog = { [key]: built(key).entry, [key2]: built(key2).entry }

  assert.equal(await claim({ storage: db, bucket, catalog, now: 0 }), null)

  await enqueue({ storage: db, bucket, catalog, key, now: 10 })
  await enqueue({ storage: db, bucket, catalog, key: key2, now: 20 })

  const c1 = await claim({ storage: db, bucket, catalog, now: 100 })
  assert.equal(c1.key, key)
  assert.equal(c1.leaseExpiresAt, 100 + leaseTtl)
  assert.equal(bucket.objects[`jobs/${key}`].state, "building")

  // Second claim gets key2 while key is still leased.
  const c2 = await claim({ storage: db, bucket, catalog, now: 110 })
  assert.equal(c2.key, key2)
  assert.equal(await claim({ storage: db, bucket, catalog, now: 120 }), null)

  // Simulate key2 already published out-of-band before its lease expires.
  bucket.objects[`v1/${key2}`] = { bytes: Buffer.from("ok"), customMetadata: { meta: "m" } }

  // After lease TTL expires, key is re-queued (attempt 2), key2 is marked exists.
  const c3 = await claim({ storage: db, bucket, catalog, now: 100 + leaseTtl + 1 })
  assert.equal(c3.key, key)
  assert.notEqual(c3.leaseId, c1.leaseId)

  // Exhaust remaining attempts until permanent failure.
  let t = 100 + leaseTtl + 1
  for (let i = 2; i < maxAttempts; i++) {
    t += leaseTtl + 1
    const next = await claim({ storage: db, bucket, catalog, now: t })
    assert.equal(next.key, key)
  }
  t += leaseTtl + 1
  assert.equal(await claim({ storage: db, bucket, catalog, now: t }), null)
  assert.equal(bucket.objects[`jobs/${key}`].state, "failed")
  assert.equal(bucket.objects[`jobs/${key}`].error, "lease expired")
  assert.equal(bucket.objects[`jobs/${key2}`].state, "exists")
})

test("heartbeat extends valid lease, rejects wrong lease, and fails after 6h limit", async () => {
  const db = storage()
  const bucket = r2()
  const catalog = { [key]: built(key).entry }
  await enqueue({ storage: db, bucket, catalog, key, now: 0 })
  const c = await claim({ storage: db, bucket, catalog, now: 1000 })

  const wrong = await heartbeat({ storage: db, bucket, catalog, key, leaseId: "wrong", now: 2000 })
  assert.equal(wrong.status, 409)

  const ok = await heartbeat({ storage: db, bucket, catalog, key, leaseId: c.leaseId, now: 5000 })
  assert.equal(ok.status, 200)
  assert.equal(ok.leaseExpiresAt, 5000 + leaseTtl)

  const expired = await heartbeat({ storage: db, bucket, catalog, key, leaseId: c.leaseId, now: 1000 + limit + 1 })
  assert.equal(expired.status, 410)
  assert.equal(bucket.objects[`jobs/${key}`].state, "failed")
  assert.equal(bucket.objects[`jobs/${key}`].error, "timed out")
})

test("HTTP coordinator full flow: enqueue -> claim -> heartbeat -> submit -> verify signature in R2", async () => {
  const b = built(key, "rg@1.0.0", Buffer.from("real-zstd-archive-bytes"))
  const db = storage()
  const bucket = r2()
  const catalog = { [key]: b.entry }
  const ctx = (now = 1000) => ({ storage: db, bucket, catalog, secret, token: TOKEN, now })

  // Unauthenticated /internal/claim is rejected.
  const unauth = await handleRequest(new Request("https://builder/internal/claim", { method: "POST" }), ctx())
  assert.equal(unauth.status, 401)

  // Service-binding POST /<key> enqueues.
  const enq = await handleRequest(new Request(`https://builder/${key}`, { method: "POST" }), ctx(100))
  assert.equal(enq.status, 202)

  // Claim.
  const claimRes = await handleRequest(new Request("https://builder/internal/claim", {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}` },
  }), ctx(200))
  assert.equal(claimRes.status, 200)
  const claimed = await claimRes.json()
  assert.equal(claimed.key, key)
  assert.deepEqual(claimed.entry, b.entry)

  // Heartbeat.
  const hbRes = await handleRequest(new Request(`https://builder/internal/heartbeat/${key}`, {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
    body: JSON.stringify({ leaseId: claimed.leaseId }),
  }), ctx(300))
  assert.equal(hbRes.status, 200)

  // Submit framed build.
  const frame = encodeSubmitFrame({
    leaseId: claimed.leaseId,
    recordId: b.record.id,
    plan: b.plan,
    index: b.index,
    indexHash: b.indexHash,
  }, b.archiveBytes)
  const subRes = await handleRequest(new Request(`https://builder/internal/submit/${key}`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${TOKEN}`,
      "Content-Type": SUBMIT_CONTENT_TYPE,
      "X-Archive-Size": String(b.archiveBytes.length),
    },
    body: frame,
    duplex: "half",
  }), ctx(400))
  assert.equal(subRes.status, 200)
  const subBody = await subRes.json()
  assert.equal(subBody.state, "published")

  // Verify R2 object and Ed25519 signature.
  const obj = bucket.objects[`v1/${key}`]
  assert.ok(obj)
  assert.deepEqual(Buffer.from(obj.bytes), b.archiveBytes)
  const meta = obj.customMetadata.meta
  assert.equal(meta.slice(0, 64), b.record.blob)
  assert.equal(meta.slice(64, 128), b.record.digest)
  const sig = Buffer.from(meta.slice(128), "hex")
  assert.ok(verify(null, Buffer.from(`anomaly.thorn.cache.v1\n${key}\n${b.record.blob}${b.record.digest}\n`), publicKey, sig))
  assert.ok(!verify(null, Buffer.from(`anomaly.thorn.cache.v1\n${key2}\n${b.record.blob}${b.record.digest}\n`), publicKey, sig))

  // Queue is now empty.
  const empty = await handleRequest(new Request("https://builder/internal/claim", {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}` },
  }), ctx(500))
  assert.equal(empty.status, 204)
})

test("submit rejects tampered archive digest, wrong size, plan mismatch, wrong build, and wrong lease", async () => {
  const b = built(key, "rg@1.0.0", Buffer.from("authentic-bytes"))
  const catalog = { [key]: b.entry }

  async function trySubmit(headerOverrides, bytes = b.archiveBytes, sizeHeader = bytes.length, leaseOverride) {
    const db = storage()
    const bucket = r2()
    const ctx = { storage: db, bucket, catalog, secret, token: TOKEN, now: 100 }
    await enqueue({ storage: db, bucket, catalog, key, now: 50 })
    const claimed = await claim({ storage: db, bucket, catalog, now: 60 })
    const frame = encodeSubmitFrame({
      leaseId: leaseOverride ?? claimed.leaseId,
      recordId: b.record.id,
      plan: b.plan,
      index: b.index,
      indexHash: b.indexHash,
      ...headerOverrides,
    }, bytes)
    const res = await handleRequest(new Request(`https://builder/internal/submit/${key}`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${TOKEN}`,
        "Content-Type": SUBMIT_CONTENT_TYPE,
        "X-Archive-Size": String(sizeHeader),
      },
      body: frame,
      duplex: "half",
    }), ctx)
    assert.equal(bucket.objects[`v1/${key}`], undefined, "tampered build must never be written to R2")
    return { status: res.status, body: await res.json() }
  }

  // 1. Tampered archive bytes (same length, different content -> blob digest mismatch).
  const tampered = await trySubmit({}, Buffer.from("TAMPERED!-bytes"))
  assert.equal(tampered.status, 422)
  assert.match(tampered.body.error, /blob digest mismatch/)

  // 2. Wrong archive size header.
  const wrongSize = await trySubmit({}, b.archiveBytes, b.archiveBytes.length + 5)
  assert.equal(wrongSize.status, 422)
  assert.match(wrongSize.body.error, /archive size mismatch/)

  // 3. Plan mismatch.
  const badPlan = await trySubmit({ plan: '{"spec":"evil"}' })
  assert.equal(badPlan.status, 422)
  assert.match(badPlan.body.error, /plan mismatch/)

  // 4. Index hash mismatch.
  const badIdx = await trySubmit({ indexHash: "0".repeat(64) })
  assert.equal(badIdx.status, 422)
  assert.match(badIdx.body.error, /index mismatch/)

  // 5. Wrong record ID.
  const badRec = await trySubmit({ recordId: `${key}-other` })
  assert.equal(badRec.status, 422)
  assert.match(badRec.body.error, /wrong build/)

  // 6. Wrong lease while another builder holds the active lease.
  const badLease = await trySubmit({}, b.archiveBytes, b.archiveBytes.length, "other-lease")
  assert.equal(badLease.status, 409)
})

test("fail endpoint stores truncated log tail and holds 7-day cooldown", async () => {
  const b = built(key)
  const db = storage()
  const bucket = r2()
  const catalog = { [key]: b.entry }
  await enqueue({ storage: db, bucket, catalog, key, now: 10 })
  const claimed = await claim({ storage: db, bucket, catalog, now: 20 })

  // Wrong lease is rejected with 409.
  const wrong = await handleRequest(new Request(`https://builder/internal/fail/${key}`, {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
    body: JSON.stringify({ leaseId: "wrong", error: "nope" }),
  }), { storage: db, bucket, catalog, secret, token: TOKEN, now: 30 })
  assert.equal(wrong.status, 409)

  // Matching lease records failure + truncated log tail.
  const ok = await handleRequest(new Request(`https://builder/internal/fail/${key}`, {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
    body: JSON.stringify({ leaseId: claimed.leaseId, error: "pack exited 1", log: "x".repeat(5000) + "link failed" }),
  }), { storage: db, bucket, catalog, secret, token: TOKEN, now: 40 })
  assert.equal(ok.status, 200)
  const job = bucket.objects[`jobs/${key}`]
  assert.equal(job.state, "failed")
  assert.equal(job.error, "pack exited 1")
  assert.ok(job.log.endsWith("link failed") && job.log.length <= 2000)
})

test("publish returns exists when another publisher wrote the key first", async () => {
  const blob = digest("data")
  const tree = "c".repeat(64)
  const make = () => ({ blob, digest: tree, body: new Response("data").body, transfer: Promise.resolve() })
  const bucket = r2()
  assert.equal(await publish(bucket, secret, key, make()), "published")
  assert.equal(await publish(bucket, secret, key, make()), "exists")
})

test("catalog and builder hash the same machine-readable plan", () => {
  assert.match(readFileSync("cache/demand/catalog.mjs", "utf8"), /\["plan", spec, "--json"\]/)
  assert.match(readFileSync("cache/builder/builder.mjs", "utf8"), /\["plan", entry\.spec, "--json"\]/)
})