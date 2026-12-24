import assert from "node:assert/strict"
import { execFileSync, spawn } from "node:child_process"
import { createHash, generateKeyPairSync, verify } from "node:crypto"
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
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
  return {
    objects,
    head: async k => objects[k] ?? null,
    get: async k => (objects[k] ? { ...objects[k], body: new Response(objects[k].bytes).body } : null),
    async put(k, body, options) {
      if (!k.startsWith("v1/")) return (objects[k] = JSON.parse(body))
      const bytes = new Uint8Array(await new Response(body).arrayBuffer())
      if (options?.sha256 && sha256(bytes) !== options.sha256) {
        throw Error("R2 sha256 mismatch")
      }
      if (options?.onlyIf?.etagDoesNotMatch === "*" && objects[k]) return null
      return (objects[k] = { bytes, options, customMetadata: options?.customMetadata })
    },
  }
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
    const catalog = {
      [buildKey]: { spec: "tiny", plan: sha256(planRaw) },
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