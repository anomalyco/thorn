import assert from "node:assert/strict"
import { execFileSync, spawn } from "node:child_process"
import { createHash, generateKeyPairSync, verify } from "node:crypto"
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import http from "node:http"
import { join, resolve } from "node:path"
import { Readable } from "node:stream"
import test from "node:test"
import { handleRequest } from "../cache/demand/jobs.mjs"
import { serve } from "../cache/worker.mjs"

const sha256 = data => createHash("sha256").update(data).digest("hex")

function makeStorage() {
  const map = new Map()
  let tx = Promise.resolve()
  const api = {
    transaction(fn) {
      return (tx = tx.then(() => fn(api)))
    },
    get: async k => map.get(k),
    put: async (k, v) => map.set(k, v),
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

function makeR2() {
  const objects = {}
  const multiparts = new Map()
  let seq = 0
  function handleFor(k, uploadId) {
    return {
      key: k,
      uploadId,
      async uploadPart(partNumber, body) {
        const rec = multiparts.get(uploadId)
        if (!rec || rec.key !== k) throw Error("no such multipart upload")
        const bytes = new Uint8Array(await new Response(body).arrayBuffer())
        const etag = `"${sha256(bytes).slice(0, 32)}"`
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
        multiparts.delete(uploadId)
      },
    }
  }
  return {
    objects,
    multiparts,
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
      if (options?.sha256 && sha256(bytes) !== options.sha256) {
        throw Error("R2 sha256 mismatch")
      }
      if (options?.onlyIf?.etagDoesNotMatch === "*" && objects[k]) return null
      return (objects[k] = { bytes, size: bytes.length, options, customMetadata: options?.customMetadata })
    },
  }
}

function startCoordinator({ db, bucket, catalog, secret, token, seenPaths = [] }) {
  const server = http.createServer(async (nodeReq, nodeRes) => {
    try {
      seenPaths.push(nodeReq.url)
      const url = `http://127.0.0.1${nodeReq.url}`
      const headers = new Headers()
      for (const [k, v] of Object.entries(nodeReq.headers)) {
        if (Array.isArray(v)) {
          for (const item of v) headers.append(k, item)
        } else if (v !== undefined) {
          headers.set(k, v)
        }
      }
      const hasBody = nodeReq.method !== "GET" && nodeReq.method !== "HEAD"
      const webReq = new Request(url, {
        method: nodeReq.method,
        headers,
        ...(hasBody ? { body: Readable.toWeb(nodeReq), duplex: "half" } : {}),
      })
      const webRes = await handleRequest(webReq, { storage: db, bucket, catalog, secret, token })
      nodeRes.statusCode = webRes.status
      for (const [k, v] of webRes.headers.entries()) nodeRes.setHeader(k, v)
      if (webRes.body) nodeRes.end(Buffer.from(await webRes.arrayBuffer()))
      else nodeRes.end()
    } catch (err) {
      nodeRes.statusCode = 500
      nodeRes.end(String(err))
    }
  })
  return new Promise(r => server.listen(0, "127.0.0.1", () => r({ server, port: server.address().port })))
}

function runNode(script, args, env) {
  return new Promise((resolvePromise, reject) => {
    const child = spawn(process.execPath, [script, ...args], { env, stdio: ["ignore", "pipe", "pipe"] })
    let stdout = ""
    let stderr = ""
    child.stdout.on("data", c => { stdout += c.toString("utf8") })
    child.stderr.on("data", c => { stderr += c.toString("utf8") })
    child.on("error", reject)
    child.on("close", code => resolvePromise({ code, stdout, stderr }))
  })
}

test("end-to-end: real bin/thorn + builder.mjs --once -> local coordinator -> verified & signed in R2", async () => {
  const root = resolve(".")
  const thornBin = join(root, "bin", "thorn")
  const cacheBase = join(root, ".cache")
  mkdirSync(cacheBase, { recursive: true })
  const tmpRoot = mkdtempSync(join(cacheBase, "builder-e2e-"))

  const registryDir = join(tmpRoot, "registry")
  const probeHome = join(tmpRoot, "probe-home")
  const builderHome = join(tmpRoot, "builder-store")
  const builderWork = join(tmpRoot, "builder-work")
  mkdirSync(join(registryDir, "tiny"), { recursive: true })
  mkdirSync(probeHome, { recursive: true })
  mkdirSync(builderHome, { recursive: true })
  mkdirSync(builderWork, { recursive: true })

  let server
  try {
    // 1. Create a tiny offline fixture recipe in our local registry.
    writeFileSync(join(registryDir, "tiny", "package.json"), JSON.stringify({
      name: "tiny",
      version: "1.0.0",
      build: "source",
    }) + "\n")
    writeFileSync(join(registryDir, "tiny", "default.js"), [
      'export default thorn.build({',
      '  name: "tiny",',
      '  script: "mkdir -p $out/bin && printf \'#!/bin/sh\\necho tiny-ok\\n\' > $out/bin/tiny && chmod +x $out/bin/tiny",',
      '})',
      '',
    ].join("\n"))

    // 2. Compute the exact build key & plan hash using bin/thorn (same algorithm as catalog.mjs).
    writeFileSync(join(probeHome, "probe.js"), 'export default thorn.build({ name: "probe", script: "true" })\n')
    const probeOut = execFileSync(thornBin, ["build", join(probeHome, "probe.js")], {
      env: { ...process.env, HOME: probeHome, THORN_HOME: probeHome, THORN_OFFLINE: "1", THORN_CACHE: "0" },
      encoding: "utf8",
    }).trim()
    const { shell } = JSON.parse(readFileSync(join(probeOut, "..", "..", "identity.json"), "utf8"))
    assert.match(shell, /^[a-f0-9]{64}$/)

    const planRaw = execFileSync(thornBin, ["plan", "tiny", "--json"], {
      env: { ...process.env, HOME: probeHome, THORN_HOME: probeHome, THORN_REGISTRY: registryDir, THORN_OFFLINE: "1", THORN_CACHE: "0" },
    })
    const plan = JSON.parse(planRaw.toString("utf8"))
    const rootStep = plan.steps[plan.roots[0]]
    const identity = {
      policy: "thorn:linux-v5",
      action: rootStep.action,
      inputs: [],
      source: "",
      shell: rootStep.action.script ? shell : "",
    }
    const buildKey = sha256(JSON.stringify(identity))
    const hostPlatform = rootStep.action.platform
    const catalog = {
      [buildKey]: { spec: "tiny", plan: sha256(planRaw), platform: hostPlatform, runsOn: rootStep.action.runsOn },
    }

    // 3. Spin up a local HTTP coordinator running the real cache/demand/jobs.mjs handler.
    const { publicKey, privateKey } = generateKeyPairSync("ed25519")
    const secret = privateKey.export({ format: "der", type: "pkcs8" }).toString("base64")
    const publicKeyHex = publicKey.export({ format: "der", type: "spki" }).subarray(-32).toString("hex")
    const token = "e2e-builder-secret-token"
    const db = makeStorage()
    const bucket = makeR2()

    server = http.createServer(async (nodeReq, nodeRes) => {
      try {
        const url = `http://127.0.0.1${nodeReq.url}`
        const headers = new Headers()
        for (const [k, v] of Object.entries(nodeReq.headers)) {
          if (Array.isArray(v)) {
            for (const item of v) headers.append(k, item)
          } else if (v !== undefined) {
            headers.set(k, v)
          }
        }
        const hasBody = nodeReq.method !== "GET" && nodeReq.method !== "HEAD"
        const webReq = new Request(url, {
          method: nodeReq.method,
          headers,
          ...(hasBody ? { body: Readable.toWeb(nodeReq), duplex: "half" } : {}),
        })
        const webRes = await handleRequest(webReq, {
          storage: db,
          bucket,
          catalog,
          secret,
          token,
        })
        nodeRes.statusCode = webRes.status
        for (const [k, v] of webRes.headers.entries()) nodeRes.setHeader(k, v)
        if (webRes.body) {
          const buf = Buffer.from(await webRes.arrayBuffer())
          nodeRes.end(buf)
        } else {
          nodeRes.end()
        }
      } catch (err) {
        nodeRes.statusCode = 500
        nodeRes.end(String(err))
      }
    })

    await new Promise(r => server.listen(0, "127.0.0.1", r))
    const { port } = server.address()
    const baseUrl = `http://127.0.0.1:${port}`

    // 4. Trigger cache miss enqueue via POST /<key> (exact service-binding trigger from cache/worker.mjs).
    const enqueueRes = await fetch(`${baseUrl}/${buildKey}`, { method: "POST" })
    assert.equal(enqueueRes.status, 202)

    // 5. Run builder.mjs --once using the real bin/thorn binary.
    const builderEnv = {
      PATH: process.env.PATH,
      COORDINATOR_URL: baseUrl,
      BUILDER_TOKEN: token,
      THORN_BIN: thornBin,
      THORN_REGISTRY: registryDir,
      THORN_HOME: builderHome,
      THORN_WORK_DIR: builderWork,
      THORN_BUILDER_VM: "0",
      THORN_BUILDER_PLATFORMS: rootStep.action.runsOn,
      THORN_CORES: "4",
      THORN_CACHE: "0",
      THORN_OFFLINE: "1",
      HEARTBEAT_INTERVAL_MS: "5000",
    }
    const run = await runNode(join(root, "cache", "builder", "builder.mjs"), ["--once"], builderEnv)
    assert.equal(run.code, 0, `builder failed: stdout=${run.stdout} stderr=${run.stderr}`)
    const outcome = JSON.parse(run.stdout.trim())
    assert.deepEqual(outcome, { claimed: true, key: buildKey, state: "published" })

    // 6. Verify signed .meta + .tar.zst landed in R2 and pass independent signature + digest checks.
    const stored = bucket.objects[`v1/${buildKey}`]
    assert.ok(stored, "expected v1/<key> in R2")
    assert.ok(stored.bytes.length > 0, "expected non-empty .tar.zst")
    const meta = stored.customMetadata.meta
    assert.match(meta, /^[0-9a-f]{256}$/)
    const blob = meta.slice(0, 64)
    const tree = meta.slice(64, 128)
    const sig = Buffer.from(meta.slice(128), "hex")
    assert.equal(sha256(stored.bytes), blob, "R2 archive bytes must match signed blob sha256")
    assert.ok(
      verify(null, Buffer.from(`anomaly.thorn.cache.v1\n${buildKey}\n${blob}${tree}\n`), publicKey, sig),
      "Ed25519 signature must verify",
    )

    // 7. Verify cache/worker.mjs serves both .meta and .tar.zst from R2.
    const metaRes = await serve(new Request(`https://anoma.ly/thorn/cache/v1/${buildKey}.meta`), bucket, publicKeyHex)
    assert.equal(metaRes.status, 200)
    assert.equal(await metaRes.text(), meta)

    const tarRes = await serve(new Request(`https://anoma.ly/thorn/cache/v1/${buildKey}.tar.zst`), bucket, publicKeyHex)
    assert.equal(tarRes.status, 200)
    const servedBytes = new Uint8Array(await tarRes.arrayBuffer())
    assert.equal(sha256(servedBytes), blob)

    // 8. Second --once sees an empty queue (204).
    const idleRun = await runNode(join(root, "cache", "builder", "builder.mjs"), ["--once"], builderEnv)
    assert.equal(idleRun.code, 0)
    assert.deepEqual(JSON.parse(idleRun.stdout.trim()), { claimed: false })
  } finally {
    if (server) await new Promise(r => server.close(r))
    execFileSync("chmod", ["-R", "u+w", tmpRoot], { stdio: "ignore" })
    rmSync(tmpRoot, { recursive: true, force: true })
  }
})

test("end-to-end: multipart upload (64 KiB parts), --platform forwarding, and --drain --max-jobs over /thorn/builder", async () => {
  const root = resolve(".")
  const cacheBase = join(root, ".cache")
  mkdirSync(cacheBase, { recursive: true })
  const tmpRoot = mkdtempSync(join(cacheBase, "builder-e2e-mp-"))
  const builderHome = join(tmpRoot, "store")
  const builderWork = join(tmpRoot, "work")
  const registryDir = join(tmpRoot, "registry")
  const callsLog = join(tmpRoot, "calls.jsonl")
  mkdirSync(builderHome, { recursive: true })
  mkdirSync(builderWork, { recursive: true })
  mkdirSync(registryDir, { recursive: true })

  // Deterministic fake thorn binary that records argv and writes a ~200 KiB archive for "big"
  // (or tiny archive for "p1"/"p2"/"p3") so we test 4-part multipart upload and --platform cleanly.
  const fakeThorn = join(tmpRoot, "fake-thorn")
  const fixtures = {}
  const makeFixture = (name, size, platform, runsOn) => {
    const k = sha256(`fixture:${name}:${platform}:${runsOn}`)
    const plan = JSON.stringify({ name, platform, runsOn })
    const bytes = Buffer.alloc(size)
    for (let i = 0; i < size; i++) bytes[i] = (i * 97 + name.charCodeAt(0)) & 0xff
    const blob = sha256(bytes)
    const tree = sha256(`tree:${name}`)
    const index = JSON.stringify({ version: 3, records: [{ id: `${k}-${name}`, blob, digest: tree }] })
    const indexHash = sha256(index)
    const blobFile = join(tmpRoot, `${blob}.bin`)
    writeFileSync(blobFile, bytes)
    fixtures[name] = { key: k, plan, blob, tree, index, indexHash, blobFile, size, platform, runsOn }
    return { key: k, entry: { spec: name, plan: sha256(plan), platform, runsOn } }
  }

  const big = makeFixture("big", 200_000, "android-arm64", "linux-amd64")
  const p1 = makeFixture("p1", 128, "linux-amd64", "linux-amd64")
  const p2 = makeFixture("p2", 128, "linux-amd64", "linux-amd64")
  const p3 = makeFixture("p3", 128, "linux-amd64", "linux-amd64")
  const win = makeFixture("winpkg", 128, "windows-amd64", "windows-amd64")
  const fixturesPath = join(tmpRoot, "fixtures.json")
  writeFileSync(fixturesPath, JSON.stringify(fixtures))

  writeFileSync(fakeThorn, [
    `#!${process.execPath}`,
    'const fs = require("node:fs");',
    'const path = require("node:path");',
    `const fixtures = JSON.parse(fs.readFileSync(${JSON.stringify(fixturesPath)}, "utf8"));`,
    `fs.appendFileSync(${JSON.stringify(callsLog)}, JSON.stringify(process.argv.slice(2)) + "\\n");`,
    'if (process.env.BUILDER_TOKEN) { console.error("LEAKED BUILDER_TOKEN"); process.exit(99); }',
    'const [cmd, ...rest] = process.argv.slice(2);',
    'if (cmd === "plan") {',
    '  process.stdout.write(fixtures[rest[0]].plan);',
    '} else if (cmd === "pack") {',
    '  const [packDir, spec] = rest;',
    '  const f = fixtures[spec];',
    '  fs.writeFileSync(path.join(packDir, f.indexHash + ".json"), f.index);',
    '  fs.copyFileSync(f.blobFile, path.join(packDir, f.blob + ".tar.zst"));',
    '  process.stdout.write(f.indexHash + "\\n");',
    '} else { process.exit(2); }',
    '',
  ].join("\n"))
  chmodSync(fakeThorn, 0o755)

  const catalog = {
    [big.key]: big.entry,
    [p1.key]: p1.entry,
    [p2.key]: p2.entry,
    [p3.key]: p3.entry,
    [win.key]: win.entry,
  }
  const { publicKey, privateKey } = generateKeyPairSync("ed25519")
  const secret = privateKey.export({ format: "der", type: "pkcs8" }).toString("base64")
  const publicKeyHex = publicKey.export({ format: "der", type: "spki" }).subarray(-32).toString("hex")
  const token = "e2e-mp-token"
  const db = makeStorage()
  const bucket = makeR2()
  const seenPaths = []
  const { server, port } = await startCoordinator({ db, bucket, catalog, secret, token, seenPaths })
  const baseUrl = `http://127.0.0.1:${port}/thorn/builder`

  try {
    const builderEnv = {
      PATH: process.env.PATH,
      COORDINATOR_URL: baseUrl,
      BUILDER_TOKEN: token,
      THORN_BIN: fakeThorn,
      THORN_REGISTRY: registryDir,
      THORN_HOME: builderHome,
      THORN_WORK_DIR: builderWork,
      THORN_BUILDER_VM: "0",
      THORN_BUILDER_PLATFORMS: "linux-amd64",
      THORN_UPLOAD_PART_BYTES: "65536",
      THORN_UPLOAD_THRESHOLD_BYTES: "65536",
      THORN_CORES: "4",
      THORN_CACHE: "0",
      THORN_OFFLINE: "1",
    }

    // 1. Multipart upload e2e (200,000 bytes / 65,536 = 4 parts) for cross-compiled android-arm64.
    assert.equal((await fetch(`${baseUrl}/${big.key}`, { method: "POST" })).status, 202)
    const mpRun = await runNode(join(root, "cache", "builder", "builder.mjs"), ["--once"], builderEnv)
    assert.equal(mpRun.code, 0, `stdout=${mpRun.stdout} stderr=${mpRun.stderr}`)
    assert.deepEqual(JSON.parse(mpRun.stdout.trim()), { claimed: true, key: big.key, state: "published" })

    assert.ok(seenPaths.includes(`/thorn/builder/internal/submit/${big.key}/init`))
    for (const n of [1, 2, 3, 4]) {
      assert.ok(seenPaths.includes(`/thorn/builder/internal/submit/${big.key}/part/${n}`), `missing part ${n}`)
    }
    assert.ok(seenPaths.includes(`/thorn/builder/internal/submit/${big.key}/complete`))
    assert.ok(!seenPaths.includes(`/thorn/builder/internal/submit/${big.key}`), "should not use single-shot submit")
    assert.deepEqual(Object.keys(bucket.objects).filter(k => k.startsWith("staging/")), [])
    assert.equal(bucket.multiparts.size, 0)

    // Verify signed .meta + .tar.zst served by cache/worker.mjs.
    const metaRes = await serve(new Request(`https://anoma.ly/thorn/cache/v1/${big.key}.meta`), bucket, publicKeyHex)
    assert.equal(metaRes.status, 200)
    const meta = await metaRes.text()
    assert.ok(verify(null, Buffer.from(`anomaly.thorn.cache.v1\n${big.key}\n${fixtures.big.blob}${fixtures.big.tree}\n`), publicKey, Buffer.from(meta.slice(128), "hex")))
    const tarRes = await serve(new Request(`https://anoma.ly/thorn/cache/v1/${big.key}.tar.zst`), bucket, publicKeyHex)
    assert.equal(tarRes.status, 200)
    assert.equal(sha256(new Uint8Array(await tarRes.arrayBuffer())), fixtures.big.blob)

    // Verify --platform android-arm64 was forwarded to both plan and pack.
    const calls = readFileSync(callsLog, "utf8").trim().split("\n").map(line => JSON.parse(line))
    assert.deepEqual(calls[0], ["plan", "big", "--json", "--platform", "android-arm64"])
    assert.equal(calls[1][0], "pack")
    assert.deepEqual(calls[1].slice(2), ["big", "--platform", "android-arm64"])

    // 2. --drain --max-jobs stops at max-jobs, then stops cleanly on 204, leaving windows-amd64 queued.
    for (const k of [win.key, p1.key, p2.key, p3.key]) {
      assert.equal((await fetch(`${baseUrl}/${k}`, { method: "POST" })).status, 202)
    }
    const drain1 = await runNode(join(root, "cache", "builder", "builder.mjs"), ["--drain", "--max-jobs", "2"], builderEnv)
    assert.equal(drain1.code, 0, `stdout=${drain1.stdout} stderr=${drain1.stderr}`)
    const lines1 = drain1.stdout.trim().split("\n").map(l => JSON.parse(l))
    assert.equal(lines1.length, 2)
    assert.ok(lines1.every(r => r.claimed && r.state === "published" && r.key !== win.key))

    const drain2 = await runNode(join(root, "cache", "builder", "builder.mjs"), ["--drain", "--max-jobs", "10"], builderEnv)
    assert.equal(drain2.code, 0, `stdout=${drain2.stdout} stderr=${drain2.stderr}`)
    const lines2 = drain2.stdout.trim().split("\n").map(l => JSON.parse(l))
    assert.equal(lines2.length, 1)
    assert.equal(lines2[0].state, "published")

    // Empty drain exits 0 with no output.
    const drain3 = await runNode(join(root, "cache", "builder", "builder.mjs"), ["--drain"], builderEnv)
    assert.equal(drain3.code, 0)
    assert.equal(drain3.stdout.trim(), "")

    // Check /internal/queue-status: 4 linux-amd64 published, 1 windows-amd64 still queued.
    const qsRes = await fetch(`${baseUrl}/internal/queue-status`, {
      method: "POST",
      headers: { Authorization: `Bearer ${token}` },
    })
    assert.equal(qsRes.status, 200)
    assert.deepEqual(await qsRes.json(), {
      platforms: {
        "linux-amd64": { queued: 0, leased: 0, failed: 0, published: 4 },
        "windows-amd64": { queued: 1, leased: 0, failed: 0, published: 0 },
      },
      totals: { queued: 1, leased: 0, failed: 0, published: 4 },
    })
  } finally {
    await new Promise(r => server.close(r))
    rmSync(tmpRoot, { recursive: true, force: true })
  }
})