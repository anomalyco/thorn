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
  maxArchiveSize,
  maxAttempts,
  publish,
  SUBMIT_CONTENT_TYPE,
  verifyAndStreamArchive,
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
  const multiparts = new Map()
  const aborted = []
  let seq = 0
  function handleFor(k, uploadId) {
    return {
      key: k,
      uploadId,
      async uploadPart(partNumber, body) {
        const rec = multiparts.get(uploadId)
        if (!rec || rec.key !== k) throw Error("no such multipart upload")
        const bytes = new Uint8Array(await new Response(body).arrayBuffer())
        const etag = `"${digest(bytes).slice(0, 32)}"`
        rec.parts.set(partNumber, { bytes, etag })
        return { partNumber, etag }
      },
      async complete(uploadedParts) {
        const rec = multiparts.get(uploadId)
        if (!rec || rec.key !== k) throw Error("no such multipart upload")
        const chunks = []
        for (const { partNumber, etag } of uploadedParts) {
          const p = rec.parts.get(partNumber)
          if (!p || p.etag !== etag) throw Error(`invalid part ${partNumber}`)
          chunks.push(p.bytes)
        }
        const bytes = Buffer.concat(chunks)
        multiparts.delete(uploadId)
        objects[k] = { bytes, size: bytes.length, options: rec.options, customMetadata: rec.options?.customMetadata }
        return objects[k]
      },
      async abort() {
        if (multiparts.delete(uploadId)) aborted.push({ key: k, uploadId })
      },
    }
  }
  return {
    objects,
    multiparts,
    aborted,
    head: async k => objects[k] ?? null,
    get: async k => (objects[k] ? { ...objects[k], size: objects[k].size ?? objects[k].bytes.length, body: new Response(objects[k].bytes).body } : null),
    delete: async k => { delete objects[k] },
    async createMultipartUpload(k, options) {
      const uploadId = `r2-mpu-${++seq}`
      multiparts.set(uploadId, { key: k, options, parts: new Map() })
      return handleFor(k, uploadId)
    },
    resumeMultipartUpload(k, uploadId) {
      return handleFor(k, uploadId)
    },
    async put(k, body, options) {
      if (!k.startsWith("v1/")) return (objects[k] = JSON.parse(body))
      const bytes = new Uint8Array(await new Response(body).arrayBuffer())
      if (options?.sha256 && digest(bytes) !== options.sha256) {
        throw Error("R2 sha256 mismatch")
      }
      if (options?.onlyIf?.etagDoesNotMatch === "*" && objects[k]) return null
      return (objects[k] = { bytes, size: bytes.length, options, customMetadata: options?.customMetadata })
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
  assert.deepEqual(claimed.entry, { ...b.entry, platform: "linux-amd64", runsOn: "linux-amd64" })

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

test("multi-platform claim routing isolates runsOn hosts and supports cross-compilation", async () => {
  const kWin = "1".repeat(64)
  const kArm = "2".repeat(64)
  const kAndroid = "3".repeat(64)
  const kLegacy = "4".repeat(64)
  const catalog = {
    [kWin]: { ...built(kWin, "jq").entry, platform: "windows-amd64", runsOn: "windows-amd64" },
    [kArm]: { ...built(kArm, "jq").entry, platform: "linux-arm64" }, // runsOn defaults to platform
    [kAndroid]: { ...built(kAndroid, "jq").entry, platform: "android-arm64", runsOn: "linux-amd64" },
    [kLegacy]: built(kLegacy, "jq").entry, // both default to linux-amd64
  }
  const db = storage()
  const bucket = r2()
  const ctx = (now = 100) => ({ storage: db, bucket, catalog, secret, token: TOKEN, now })
  const postClaim = (body, now = 100, prefix = "") => handleRequest(
    new Request(`https://anoma.ly${prefix}/internal/claim`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${TOKEN}`,
        ...(body !== undefined ? { "Content-Type": "application/json" } : {}),
      },
      ...(body !== undefined ? { body: typeof body === "string" ? body : JSON.stringify(body) } : {}),
    }),
    ctx(now),
  )

  await enqueue({ storage: db, bucket, catalog, key: kWin, now: 10 })
  await enqueue({ storage: db, bucket, catalog, key: kArm, now: 20 })
  await enqueue({ storage: db, bucket, catalog, key: kAndroid, now: 30 })
  await enqueue({ storage: db, bucket, catalog, key: kLegacy, now: 40 })

  // Invalid platforms payload rejected.
  assert.equal((await postClaim({ platforms: [] })).status, 400)
  assert.equal((await postClaim({ platforms: ["bad;platform"] })).status, 400)
  assert.equal((await postClaim("{not-json")).status, 400)

  // Empty body defaults to linux-amd64: gets android-arm64 (runsOn linux-amd64), skips win & arm64.
  const r1 = await postClaim(undefined, 100)
  assert.equal(r1.status, 200)
  const c1 = await r1.json()
  assert.equal(c1.key, kAndroid)
  assert.equal(c1.entry.platform, "android-arm64")
  assert.equal(c1.entry.runsOn, "linux-amd64")

  // Explicit linux-amd64 with /thorn/builder/ prefix gets legacy entry, then 204.
  const res2 = await postClaim({ platforms: ["linux-amd64"] }, 110, "/thorn/builder")
  assert.equal(res2.status, 200)
  const c2 = await res2.json()
  assert.equal(c2.key, kLegacy)
  assert.equal(c2.entry.platform, "linux-amd64")
  assert.equal(c2.entry.runsOn, "linux-amd64")

  assert.equal((await postClaim({ platforms: ["linux-amd64"] }, 120)).status, 204)

  // windows-amd64 builder claims windows-amd64 only.
  const rw = await postClaim({ platforms: ["windows-amd64"] }, 130)
  assert.equal(rw.status, 200)
  const cw = await rw.json()
  assert.equal(cw.key, kWin)
  assert.equal(cw.entry.platform, "windows-amd64")
  assert.equal(cw.entry.runsOn, "windows-amd64")
  assert.equal((await postClaim({ platforms: ["windows-amd64"] }, 140)).status, 204)

  // Even after windows lease expires, linux-amd64 never steals it (requeues it for windows).
  await fail({ storage: db, bucket, catalog, key: kAndroid, leaseId: c1.leaseId, error: "x", now: 150 })
  await fail({ storage: db, bucket, catalog, key: kLegacy, leaseId: c2.leaseId, error: "x", now: 150 })
  assert.equal((await postClaim({ platforms: ["linux-amd64"] }, 130 + leaseTtl + 1)).status, 204)
  assert.equal((await db.get(`job:${kWin}`)).state, "queued")

  // linux-arm64 builder claims linux-arm64.
  const ra = await postClaim({ platforms: ["linux-arm64"] }, 130 + leaseTtl + 2)
  assert.equal(ra.status, 200)
  assert.equal((await ra.json()).key, kArm)
})

test("POST /internal/queue-status returns counts grouped by runsOn and strips /thorn/builder/", async () => {
  const k1 = "1".repeat(64)
  const k2 = "2".repeat(64)
  const k3 = "3".repeat(64)
  const k4 = "4".repeat(64)
  const catalog = {
    [k1]: { ...built(k1).entry, platform: "android-arm64", runsOn: "linux-amd64" },
    [k2]: built(k2).entry,
    [k3]: { ...built(k3).entry, platform: "linux-arm64", runsOn: "linux-arm64" },
    [k4]: { ...built(k4).entry, platform: "windows-amd64", runsOn: "windows-amd64" },
  }
  const db = storage()
  const bucket = r2()
  const ctx = { storage: db, bucket, catalog, secret, token: TOKEN, now: 100 }

  await enqueue({ storage: db, bucket, catalog, key: k1, now: 10 })
  await enqueue({ storage: db, bucket, catalog, key: k2, now: 20 })
  await enqueue({ storage: db, bucket, catalog, key: k3, now: 30 })
  await enqueue({ storage: db, bucket, catalog, key: k4, now: 40 })
  await claim({ storage: db, bucket, catalog, platforms: ["linux-amd64"], now: 50 }) // k1 leased
  await fail({ storage: db, bucket, catalog, key: k3, error: "boom", now: 60 }) // k3 failed
  await db.put(`job:${k4}`, { key: k4, state: "published", at: 70, attempt: 1 }) // k4 published

  const unauth = await handleRequest(new Request("https://anoma.ly/thorn/builder/internal/queue-status", { method: "POST" }), ctx)
  assert.equal(unauth.status, 401)

  const res = await handleRequest(new Request("https://anoma.ly/thorn/builder/internal/queue-status", {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}` },
  }), ctx)
  assert.equal(res.status, 200)
  assert.deepEqual(await res.json(), {
    platforms: {
      "linux-amd64": { queued: 1, leased: 1, failed: 0, published: 0 },
      "linux-arm64": { queued: 0, leased: 0, failed: 1, published: 0 },
      "windows-amd64": { queued: 0, leased: 0, failed: 0, published: 1 },
    },
    totals: { queued: 1, leased: 1, failed: 1, published: 1 },
  })
})

test("multipart submit publishes signed archive via staging, deletes staging, and strips /thorn/builder/", async () => {
  assert.equal(maxArchiveSize, 1_073_741_824)
  const payload = Buffer.alloc(200_000)
  for (let i = 0; i < payload.length; i++) payload[i] = (i * 73 + 19) & 0xff
  const b = built(key, "blood@1.0.0", payload)
  const db = storage()
  const bucket = r2()
  const catalog = { [key]: b.entry }
  const ctx = (now = 100) => ({ storage: db, bucket, catalog, secret, token: TOKEN, now })
  const base = "https://anoma.ly/thorn/builder"

  await enqueue({ storage: db, bucket, catalog, key, now: 10 })
  const claimed = await claim({ storage: db, bucket, catalog, now: 20 })

  const partBytes = 65_536
  const partCount = Math.ceil(payload.length / partBytes)

  // Reject > 1 GiB.
  const tooBig = await handleRequest(new Request(`${base}/internal/submit/${key}/init`, {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
    body: JSON.stringify({
      leaseId: claimed.leaseId, recordId: b.record.id, plan: b.plan, index: b.index, indexHash: b.indexHash,
      archiveSize: maxArchiveSize + 1, partCount: 1,
    }),
  }), ctx(30))
  assert.equal(tooBig.status, 400)

  // Init.
  const initRes = await handleRequest(new Request(`${base}/internal/submit/${key}/init`, {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
    body: JSON.stringify({
      leaseId: claimed.leaseId, recordId: b.record.id, plan: b.plan, index: b.index, indexHash: b.indexHash,
      archiveSize: payload.length, partCount,
    }),
  }), ctx(40))
  assert.equal(initRes.status, 200)
  const { state, uploadId } = await initRes.json()
  assert.equal(state, "uploading")
  assert.ok(uploadId)
  // Staging upload must NOT carry signed customMetadata yet.
  const [mpuRec] = [...bucket.multiparts.values()]
  assert.ok(mpuRec.key.startsWith(`staging/${key}-`))
  assert.equal(mpuRec.options?.customMetadata, undefined)
  assert.equal(bucket.objects[`v1/${key}`], undefined)

  // Upload parts.
  for (let n = 1; n <= partCount; n++) {
    const slice = payload.subarray((n - 1) * partBytes, Math.min(n * partBytes, payload.length))
    const pRes = await handleRequest(new Request(`${base}/internal/submit/${key}/part/${n}`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${TOKEN}`,
        "X-Upload-Id": uploadId,
        "X-Lease-Id": claimed.leaseId,
        "X-Part-Size": String(slice.length),
      },
      body: slice,
    }), ctx(50 + n))
    assert.equal(pRes.status, 200)
  }

  // Complete.
  const compRes = await handleRequest(new Request(`${base}/internal/submit/${key}/complete`, {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
    body: JSON.stringify({ uploadId, leaseId: claimed.leaseId }),
  }), ctx(100))
  assert.equal(compRes.status, 200)
  assert.equal((await compRes.json()).state, "published")

  // Verify signed object in R2 and zero leftover staging/DO state.
  const obj = bucket.objects[`v1/${key}`]
  assert.ok(obj)
  assert.deepEqual(Buffer.from(obj.bytes), payload)
  const meta = obj.customMetadata.meta
  assert.ok(verify(null, Buffer.from(`anomaly.thorn.cache.v1\n${key}\n${b.record.blob}${b.record.digest}\n`), publicKey, Buffer.from(meta.slice(128), "hex")))
  assert.deepEqual(Object.keys(bucket.objects).filter(k => k.startsWith("staging/")), [])
  assert.equal(bucket.multiparts.size, 0)
  assert.equal((await db.list({ prefix: "upload:" })).size, 0)

  // Subsequent init returns exists without starting a multipart upload.
  const again = await handleRequest(new Request(`${base}/internal/submit/${key}/init`, {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
    body: JSON.stringify({
      leaseId: claimed.leaseId, recordId: b.record.id, plan: b.plan, index: b.index, indexHash: b.indexHash,
      archiveSize: payload.length, partCount,
    }),
  }), ctx(110))
  assert.equal(again.status, 200)
  assert.equal((await again.json()).state, "exists")
  assert.equal(bucket.multiparts.size, 0)
})

test("multipart submit rejects tampered bytes, wrong size, missing/bad part, wrong lease, and cleans up on abort", async () => {
  const payload = Buffer.from("0123456789abcdef".repeat(100)) // 1600 bytes
  const b = built(key, "gcc@1.0.0", payload)
  const catalog = { [key]: b.entry }
  const base = "https://anoma.ly/thorn/builder"

  async function setup(partCount = 2) {
    const db = storage()
    const bucket = r2()
    const ctx = { storage: db, bucket, catalog, secret, token: TOKEN, now: 100 }
    await enqueue({ storage: db, bucket, catalog, key, now: 10 })
    const claimed = await claim({ storage: db, bucket, catalog, now: 20 })
    const init = async (leaseId = claimed.leaseId, archiveSize = payload.length) => handleRequest(
      new Request(`${base}/internal/submit/${key}/init`, {
        method: "POST",
        headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
        body: JSON.stringify({
          leaseId, recordId: b.record.id, plan: b.plan, index: b.index, indexHash: b.indexHash,
          archiveSize, partCount,
        }),
      }),
      ctx,
    )
    const part = (uploadId, n, bytes, { leaseId = claimed.leaseId, size = bytes.length } = {}) => handleRequest(
      new Request(`${base}/internal/submit/${key}/part/${n}`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${TOKEN}`,
          "X-Upload-Id": uploadId,
          "X-Lease-Id": leaseId,
          "X-Part-Size": String(size),
        },
        body: bytes,
      }),
      ctx,
    )
    const complete = (uploadId, leaseId = claimed.leaseId) => handleRequest(
      new Request(`${base}/internal/submit/${key}/complete`, {
        method: "POST",
        headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
        body: JSON.stringify({ uploadId, leaseId }),
      }),
      ctx,
    )
    const abort = (uploadId, leaseId = claimed.leaseId) => handleRequest(
      new Request(`${base}/internal/submit/${key}/abort`, {
        method: "POST",
        headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
        body: JSON.stringify({ uploadId, leaseId }),
      }),
      ctx,
    )
    const assertClean = async () => {
      assert.equal(bucket.objects[`v1/${key}`], undefined)
      assert.deepEqual(Object.keys(bucket.objects).filter(k => k.startsWith("staging/")), [])
      assert.equal(bucket.multiparts.size, 0)
      assert.equal((await db.list({ prefix: "upload:" })).size, 0)
    }
    return { db, bucket, claimed, init, part, complete, abort, assertClean }
  }

  // 1. Tampered part bytes (same size, wrong digest) -> 422 and staging deleted.
  {
    const s = await setup(2)
    const { uploadId } = await (await s.init()).json()
    const bad = Buffer.from(payload.subarray(800))
    bad[0] ^= 0xff
    assert.equal((await s.part(uploadId, 1, payload.subarray(0, 800))).status, 200)
    assert.equal((await s.part(uploadId, 2, bad)).status, 200)
    const res = await s.complete(uploadId)
    assert.equal(res.status, 422)
    assert.match((await res.json()).error, /blob digest mismatch/)
    await s.assertClean()
  }

  // 2. Wrong part size header -> 422; wrong total size -> 422 and aborted.
  {
    const s = await setup(2)
    const { uploadId } = await (await s.init()).json()
    const badPart = await s.part(uploadId, 1, payload.subarray(0, 800), { size: 801 })
    assert.equal(badPart.status, 422)
    assert.equal((await s.part(uploadId, 3, payload.subarray(0, 10))).status, 400)
    assert.equal((await s.part(uploadId, 1, payload.subarray(0, 700))).status, 200)
    assert.equal((await s.part(uploadId, 2, payload.subarray(800))).status, 200)
    const res = await s.complete(uploadId)
    assert.equal(res.status, 422)
    assert.match((await res.json()).error, /archive size mismatch/)
    assert.equal(s.bucket.aborted.length, 1)
    await s.assertClean()
  }

  // 3. Missing part -> 422 and aborted.
  {
    const s = await setup(2)
    const { uploadId } = await (await s.init()).json()
    assert.equal((await s.part(uploadId, 1, payload.subarray(0, 800))).status, 200)
    const res = await s.complete(uploadId)
    assert.equal(res.status, 422)
    assert.match((await res.json()).error, /missing part 2/)
    assert.equal(s.bucket.aborted.length, 1)
    await s.assertClean()
  }

  // 4. Wrong lease rejected on init, part, complete, abort; valid abort cleans up.
  {
    const s = await setup(2)
    assert.equal((await s.init("wrong-lease")).status, 409)
    const { uploadId } = await (await s.init()).json()
    assert.equal((await s.part(uploadId, 1, payload.subarray(0, 800), { leaseId: "wrong-lease" })).status, 409)
    assert.equal((await s.complete(uploadId, "wrong-lease")).status, 409)
    assert.equal((await s.abort(uploadId, "wrong-lease")).status, 409)
    assert.equal((await s.abort(uploadId)).status, 200)
    assert.equal(s.bucket.aborted.length, 1)
    await s.assertClean()
  }
})

test("verifyAndStreamArchive uses crypto.DigestStream when available", async () => {
  let used = 0
  class FakeDigestStream extends WritableStream {
    constructor(alg) {
      assert.equal(alg, "SHA-256")
      const h = createHash("sha256")
      let resolveDigest
      let rejectDigest
      const digestPromise = new Promise((res, rej) => { resolveDigest = res; rejectDigest = rej })
      super({
        write(chunk) { h.update(chunk) },
        close() {
          const b = h.digest()
          resolveDigest(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength))
        },
        abort(reason) { rejectDigest(reason) },
      })
      used += 1
      this.digest = digestPromise
    }
  }
  const prev = Object.getOwnPropertyDescriptor(crypto, "DigestStream")
  Object.defineProperty(crypto, "DigestStream", { value: FakeDigestStream, configurable: true })
  try {
    const data = Buffer.from("digest-stream-payload")
    const ok = verifyAndStreamArchive(new Response(data).body, digest(data), data.length)
    const [, out] = await Promise.all([ok.transfer, new Response(ok.body).arrayBuffer()])
    assert.deepEqual(Buffer.from(out), data)
    assert.equal(used, 1)

    const bad = verifyAndStreamArchive(new Response(data).body, "0".repeat(64), data.length)
    await assert.rejects(
      Promise.all([bad.transfer, new Response(bad.body).arrayBuffer()]),
      /blob digest mismatch/,
    )
    assert.equal(used, 2)
  } finally {
    if (prev) Object.defineProperty(crypto, "DigestStream", prev)
    else delete crypto.DigestStream
  }
})

test("catalog and builder hash the same machine-readable plan", () => {
  const catalogSrc = readFileSync("cache/demand/catalog.mjs", "utf8")
  const builderSrc = readFileSync("cache/builder/builder.mjs", "utf8")
  assert.match(catalogSrc, /\["plan", spec, "--json"\]/)
  assert.match(builderSrc, /\["plan", entry\.spec, "--json"\]/)
  assert.match(catalogSrc, /planArgs\.push\("--platform", targetPlatform\)/)
  assert.match(builderSrc, /planArgs\.push\("--platform", targetPlatform\)/)
})