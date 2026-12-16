import assert from "node:assert/strict"
import { generateKeyPairSync, verify, createHash } from "node:crypto"
import test from "node:test"
import { enqueue, drainOne } from "../cache/demand/queue.mjs"
import { approved, publish } from "../cache/demand/jobs.mjs"
import { serve } from "../cache/worker.mjs"

const key = "a".repeat(64)

function storage() {
  const rows = new Map()
  let tx = Promise.resolve(), alarm
  return {
    transaction(fn) { return tx = tx.then(() => fn(this)) },
    get: k => structuredClone(rows.get(k)),
    put: (k, v) => rows.set(k, structuredClone(v)),
    delete: k => rows.delete(k),
    list: () => structuredClone(rows),
    getAlarm: () => alarm,
    setAlarm: t => { alarm = t },
  }
}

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

test("one job across a burst, a running build, and a retry", async t => {
  t.mock.method(console, "error", () => {})
  const db = storage()
  const burst = () => Promise.all(Array.from({length: 100}, () => enqueue(db, key)))
  assert.equal((await burst()).filter(Boolean).length, 1)
  let starting, stop
  const live = new Promise(resolve => { starting = resolve })
  const finish = new Promise((resolve, reject) => { stop = reject })
  let calls = 0
  const work = drainOne(db, async () => {
    calls++
    starting()
    await finish
  })
  await live
  assert.equal((await burst()).some(Boolean), false)
  stop(new Error("retry test"))
  await work
  assert.equal((await burst()).some(Boolean), false)
  await drainOne(db, () => { calls++ })
  assert.equal(calls, 1)
  await drainOne(db, async (id, attempt) => {
    assert.equal(id, key)
    assert.equal(attempt, 2)
    calls++
  }, db.get(key).due)
  assert.equal(calls, 2)
  assert.equal(db.list().size, 0)
})

test("container signature binds the requested key, compressed bytes and tree", async () => {
  const { publicKey, privateKey } = generateKeyPairSync("ed25519")
  const secret = privateKey.export({format:"der",type:"pkcs8"}).toString("base64")
  const blob = createHash("sha256").update("data").digest("hex")
  const tree = "c".repeat(64)
  const response = new Response("data", { headers: {
    "X-Thorn-Blob":blob, "X-Thorn-Tree":tree, "Content-Length":"4",
  } })
  let writes = 0
  const bucket = { async put(path, body, options) {
    writes++
    assert.equal(path, `v1/${key}`)
    assert.equal(await new Response(body).text(), "data")
    assert.equal(options.sha256, blob)
    assert.equal(options.onlyIf.etagDoesNotMatch, "*")
    const {meta} = options.customMetadata
    assert.equal(meta.slice(0,128),blob+tree)
    const check = id => verify(null, Buffer.from(`anomaly.thorn.cache.v1\n${id}\n${blob}${tree}\n`), publicKey, Buffer.from(meta.slice(128),"hex"))
    assert.ok(check(key))
    assert.ok(!check("d".repeat(64)))
  } }
  await publish(bucket, secret, key, response)
  await assert.rejects(publish(bucket, secret, key, new Response(null,{status:502})))
  assert.equal(writes,1)
})
