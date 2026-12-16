import assert from "node:assert/strict"
import { generateKeyPairSync, verify, createHash } from "node:crypto"
import test from "node:test"
import { approved, build, publish, schedule } from "../cache/demand/jobs.mjs"
import { serve } from "../cache/worker.mjs"

const key = "a".repeat(64)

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
})

test("only a matching plan can start thorn pack", async () => {
  const commands = []
  const vm = {
    async exec(args) {
      commands.push(args)
      return { output: async () => ({ stdout: Buffer.from("changed"), exitCode: 0 }) }
    },
  }
  await assert.rejects(build(vm, {spec:"jq", plan:key}, key), /plan mismatch/)
  assert.deepEqual(commands, [["/thorn","plan","jq"]])
})

test("container signature binds the requested key, compressed bytes and tree", async () => {
  const { publicKey, privateKey } = generateKeyPairSync("ed25519")
  const secret = privateKey.export({format:"der",type:"pkcs8"}).toString("base64")
  const blob = createHash("sha256").update("data").digest("hex")
  const tree = "c".repeat(64)
  const response = { blob, digest: tree, body: new Response("data").body }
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
  await assert.rejects(publish(bucket, secret, key, { ...response, digest: "invalid" }))
  assert.equal(writes,1)
})

test("direct exec reads only the matching build from a verified pack", async t => {
  const digest = bytes => createHash("sha256").update(bytes).digest("hex")
  const blob = digest("archive")
  const record = { id: key + "-rg", digest: digest("tree"), blob }
  const index = JSON.stringify({ version: 3, records: [{ id: key + "-tool" }, record] })
  const commands = [
    [["/thorn", "plan", "rg@1.0.0"], "plan"],
    [["/thorn", "pack", "/tmp/pack", "rg@1.0.0"], digest(index) + "\n"],
    [["/busybox", "cat", "/tmp/pack/" + digest(index) + ".json"], index],
    [["/busybox", "stat", "-c", "%s", "/tmp/pack/" + blob + ".tar.zst"], "7"],
    [["/busybox", "cat", "/tmp/pack/" + blob + ".tar.zst"], null],
  ]
  const vm = {
    async exec(args) {
      const [expected, data] = commands.shift()
      assert.deepEqual(args, expected)
      if (data === null) return { stdout: new Response("archive").body, exitCode: Promise.resolve(0) }
      return { output: async () => ({ stdout: Buffer.from(data), exitCode: 0 }) }
    },
  }
  globalThis.FixedLengthStream = class extends TransformStream {
    constructor(size) { super(); assert.equal(size, 7) }
  }
  t.after(() => { delete globalThis.FixedLengthStream })
  const result = await build(vm, { spec:"rg@1.0.0", plan:digest("plan") }, key)
  assert.equal(await new Response(result.body).text(), "archive")
  await result.transfer
  assert.equal(result.digest, record.digest)
  assert.equal(commands.length, 0)
})
