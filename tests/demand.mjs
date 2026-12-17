import assert from "node:assert/strict"
import { generateKeyPairSync, verify, createHash } from "node:crypto"
import { readFileSync } from "node:fs"
import test from "node:test"
import { advance, approved, collect, cooldown, limit, poll, publish, queue, retry, schedule } from "../cache/demand/jobs.mjs"
import { serve } from "../cache/worker.mjs"

const key = "a".repeat(64)
const digest = bytes => createHash("sha256").update(bytes).digest("hex")
globalThis.FixedLengthStream = class extends TransformStream {
  constructor(size) { super(); this.size = size }
}
console.error = () => {}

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

test("concurrent misses arm one alarm per key, including while it runs", async () => {
  function instance() {
    const row = {}
    let tx = Promise.resolve()
    return {
      transaction(fn) { return tx = tx.then(() => fn(this)) },
      get: k => row[k],
      put: fields => Object.assign(row, fields),
      getAlarm: () => row.alarm,
      setAlarm: t => { row.alarm = t },
    }
  }
  const first = instance()
  const burst = () => Promise.all(Array.from({ length: 100 }, () => schedule(first, key)))
  assert.equal((await burst()).filter(Boolean).length, 1)
  assert.equal(first.get("key"), key)
  first.setAlarm(null) // During the alarm getAlarm returns null.
  assert.equal((await burst()).some(Boolean), false)
  assert.equal(await schedule(instance(), "b".repeat(64)), true)
  const failed = instance()
  failed.put({ until: Date.now() + cooldown })
  assert.equal(await schedule(failed, key), false)
})

// A container whose files are what the image's /job left in /tmp.
function vm(files = {}) {
  return {
    running: false, starts: [], destroyed: 0, files,
    start(options) { this.running = true; this.starts.push(options) },
    async destroy() { this.running = false; this.destroyed++ },
    async setInactivityTimeout(ms) { this.idle = ms },
    async exec(args) {
      if (this.broken) throw Error(this.broken)
      const [, command, ...rest] = args
      const path = rest.at(-1)
      const data = command === "stat" ? files[path] && String(files[path].length) : files[path]
      if (command === "cat" && path.endsWith(".tar.zst"))
        return { stdout: new Response(data).body, exitCode: Promise.resolve(this.catExit ?? 0) }
      return { output: async () => ({ stdout: Buffer.from(data ?? ""), exitCode: data === undefined ? 1 : 0 }) }
    },
  }
}

function storage() {
  const row = {}
  return {
    row,
    get: async k => row[k],
    put: async (k, v) => { typeof k === "object" ? Object.assign(row, k) : row[k] = v },
    delete: async k => { delete row[k] },
  }
}

function r2() {
  const objects = {}
  return {
    objects,
    head: async k => objects[k] ?? null,
    async put(k, body, options) {
      if (!k.startsWith("v1/")) return objects[k] = JSON.parse(body)
      await new Response(body).arrayBuffer()
      if (objects[k]) return null
      return objects[k] = { options }
    },
  }
}

function built(spec = "rg@1.0.0") {
  const blob = digest("archive")
  const record = { id: `${key}-${spec.split("@")[0]}`, digest: digest("tree"), blob }
  const index = JSON.stringify({ version: 3, records: [{ id: key + "-tool" }, record] })
  return {
    entry: { spec, plan: digest("plan") },
    record,
    files: {
      "/tmp/job/plan": "plan",
      "/tmp/job/index": digest(index) + "\n",
      [`/tmp/pack/${digest(index)}.json`]: index,
      [`/tmp/pack/${blob}.tar.zst`]: "archive",
    },
  }
}

const secret = generateKeyPairSync("ed25519").privateKey.export({ format: "der", type: "pkcs8" }).toString("base64")

test("a changed plan is final and never reaches the pack", async () => {
  const { entry, files } = built()
  files["/tmp/job/plan"] = "changed"
  await assert.rejects(collect(vm(files), entry, key), e => e.final && /plan mismatch/.test(e.message))
})

test("container signature binds the requested key, compressed bytes and tree", async () => {
  const { publicKey, privateKey } = generateKeyPairSync("ed25519")
  const secret = privateKey.export({format:"der",type:"pkcs8"}).toString("base64")
  const blob = digest("data")
  const tree = "c".repeat(64)
  const response = () => ({ blob, digest: tree, body: new Response("data").body, transfer: Promise.resolve() })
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
    return writes === 1 ? {} : null
  } }
  assert.equal(await publish(bucket, secret, key, response()), "published")
  assert.equal(await publish(bucket, secret, key, response()), "exists")
  await assert.rejects(publish(bucket, secret, key, { ...response(), digest: "invalid" }))
  assert.equal(writes, 2)
})

test("direct exec reads only the matching build from a verified pack", async () => {
  const { entry, record, files } = built()
  const result = await collect(vm(files), entry, key)
  assert.equal(await new Response(result.body).text(), "archive")
  await result.transfer
  assert.equal(result.digest, record.digest)
  const failing = vm(files)
  failing.catExit = 1
  const broken = await collect(failing, entry, key)
  await new Response(broken.body).arrayBuffer()
  await assert.rejects(broken.transfer, /cat exited 1/)
})

test("alarms start the build once, poll it, then publish and stop the container", async () => {
  const { entry, files } = built()
  const container = vm({})
  const db = storage()
  const bucket = r2()
  const step = now => advance({ storage: db, container, bucket, secret, key, entry, now })
  assert.equal(await step(0), poll)
  assert.deepEqual(container.starts, [{ enableInternet: true, env: { SPEC: entry.spec, PLAN: entry.plan } }])
  assert.ok(container.idle > poll)
  assert.equal(bucket.objects[`jobs/${key}`].state, "building")
  assert.equal(await step(poll), 2 * poll)
  assert.equal(container.starts.length, 1)
  Object.assign(files, { "/tmp/job/result": "ok\n" })
  Object.assign(container.files, files)
  assert.equal(await step(2 * poll), null)
  assert.equal(bucket.objects[`jobs/${key}`].state, "published")
  assert.ok(bucket.objects[`v1/${key}`])
  assert.equal(container.running, false)
  assert.equal(db.row.job, undefined)
  assert.equal(await step(3 * poll), null)
  assert.equal(bucket.objects[`jobs/${key}`].state, "exists")
  assert.equal(container.starts.length, 1)
})

test("deterministic failures are final, keep the log tail and hold the key", async () => {
  const cases = [
    [{ "/tmp/job/result": "pack exited 1", "/tmp/job/log": "x".repeat(5000) + "error: link failed" }, "pack exited 1"],
    [{ ...built().files, "/tmp/job/result": "ok", "/tmp/job/plan": "other", "/tmp/job/log": "" }, "plan mismatch"],
    [{ ...built("other").files, "/tmp/job/result": "ok", "/tmp/job/log": "" }, "wrong build"],
  ]
  for (const [files, error] of cases) {
    const container = vm(files)
    const db = storage()
    const bucket = r2()
    const step = now => advance({ storage: db, container, bucket, secret, key, entry: built().entry, now })
    await step(0)
    assert.equal(await step(poll), null)
    const job = bucket.objects[`jobs/${key}`]
    assert.equal(job.state, "failed")
    assert.equal(job.error, error)
    if (error === "pack exited 1") assert.ok(job.log.endsWith("link failed") && job.log.length <= 2000)
    assert.equal(db.row.until, poll + cooldown)
    assert.equal(container.running, false)
    assert.equal(bucket.objects[`v1/${key}`], undefined)
  }
})

test("transient errors retry without restarting; lost or stuck containers are bounded", async () => {
  const container = vm({})
  const db = storage()
  const bucket = r2()
  const step = now => advance({ storage: db, container, bucket, secret, key, entry: built().entry, now })
  await step(0)
  container.broken = "connection lost"
  const later = await step(poll)
  assert.ok(later >= poll + retry && later < poll + 5 * retry)
  assert.equal(bucket.objects[`jobs/${key}`].state, "retrying")
  assert.equal(container.running, true)
  delete container.broken
  for (let i = 0; i < 2; i++) {
    container.running = false
    assert.equal(await step(poll), 2 * poll)
  }
  assert.equal(container.starts.length, 3)
  container.running = false
  assert.equal(await step(poll), null)
  assert.equal(bucket.objects[`jobs/${key}`].error, "container stopped")

  const slow = vm({ "/tmp/job/log": "still compiling" })
  const other = storage()
  await advance({ storage: other, container: slow, bucket, secret, key, entry: built().entry, now: 0 })
  assert.equal(await advance({ storage: other, container: slow, bucket, secret, key, entry: built().entry, now: limit + 1 }), null)
  assert.equal(bucket.objects[`jobs/${key}`].error, "timed out")
  assert.equal(slow.running, false)
})

test("a full container pool waits without using restarts, then gives up after the queue limit", async () => {
  const container = vm({})
  const start = container.start
  container.start = () => { throw Error("Maximum number of running container instances exceeded") }
  const db = storage()
  const bucket = r2()
  const step = now => advance({ storage: db, container, bucket, secret, key, entry: built().entry, now, random: () => 0 })
  for (let i = 0; i < 5; i++) assert.equal(await step(i * retry), (i + 1) * retry)
  assert.equal(db.row.job.attempt, 0)
  assert.equal(bucket.objects[`jobs/${key}`].state, "retrying")
  container.start = start
  assert.equal(await step(5 * retry), 5 * retry + poll)
  assert.equal(db.row.job.attempt, 1)
  assert.equal(db.row.job.queued, 0)

  const full = vm({})
  full.start = () => { throw Error("Maximum number of running container instances exceeded") }
  const other = storage()
  await advance({ storage: other, container: full, bucket, secret, key, entry: built().entry, now: 0 })
  assert.ok(await advance({ storage: other, container: full, bucket, secret, key, entry: built().entry, now: limit + 1 }) > limit)
  assert.equal(await advance({ storage: other, container: full, bucket, secret, key, entry: built().entry, now: queue + 1 }), null)
  assert.match(bucket.objects[`jobs/${key}`].error, /^gave up: Maximum number/)
})

test("the catalog and the VM hash the same machine-readable plan", () => {
  assert.match(readFileSync("cache/demand/catalog.mjs", "utf8"), /\["plan", spec, "--json"\]/)
  assert.match(readFileSync("cache/demand/image/job", "utf8"), /\/thorn plan "\$SPEC" --json >/)
})
