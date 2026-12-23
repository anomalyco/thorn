#!/usr/bin/env node
// Outbound-polling bare-metal builder daemon for Thorn's global binary cache.
// Security boundary: holds ZERO signing keys, ZERO R2 credentials, and opens
// ZERO inbound ports. Only talks outbound HTTPS to the Coordinator Worker.
import { spawn } from "node:child_process"
import { createHash } from "node:crypto"
import { createReadStream, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync } from "node:fs"
import { cpus } from "node:os"
import { join } from "node:path"
import { Readable } from "node:stream"
import { encodeSubmitFrame, SUBMIT_CONTENT_TYPE } from "../demand/jobs.mjs"

const hash = /^[a-f0-9]{64}$/
const sha256 = data => createHash("sha256").update(data).digest("hex")

export function loadConfig(env = process.env, argv = process.argv.slice(2)) {
  const coordinatorUrl = (env.COORDINATOR_URL ?? "").replace(/\/+$/, "")
  const token = env.BUILDER_TOKEN ?? ""
  if (!coordinatorUrl) throw Error("COORDINATOR_URL is required")
  if (!token) throw Error("BUILDER_TOKEN is required")
  return {
    once: argv.includes("--once"),
    coordinatorUrl,
    token,
    thornBin: env.THORN_BIN || "/var/lib/thorn-builder/bin/thorn",
    registry: env.THORN_REGISTRY || "/var/lib/thorn-builder/registry",
    thornHome: env.THORN_HOME || "/var/lib/thorn-builder/store",
    workDir: env.THORN_WORK_DIR || "/var/lib/thorn-builder/work",
    cores: env.THORN_CORES || String(Math.max(1, cpus().length)),
    thornCache: env.THORN_CACHE ?? "1",
    thornOffline: env.THORN_OFFLINE,
    approvedPath: env.APPROVED_JSON || "",
    pollIntervalMs: Number(env.POLL_INTERVAL_MS || 5000),
    heartbeatIntervalMs: Number(env.HEARTBEAT_INTERVAL_MS || 60000),
  }
}

function buildEnv(cfg) {
  const env = {
    PATH: process.env.PATH || "/usr/local/bin:/usr/bin:/bin",
    HOME: cfg.thornHome,
    THORN_HOME: cfg.thornHome,
    THORN_REGISTRY: cfg.registry,
    THORN_CORES: cfg.cores,
    THORN_CACHE: cfg.thornCache,
  }
  if (cfg.thornOffline !== undefined) env.THORN_OFFLINE = cfg.thornOffline
  return env
}

// Spawn a child process asynchronously so the event loop can continue sending heartbeats.
function runCommand(bin, args, env, { captureStdout = true, logLimit = 8192 } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(bin, args, { env, stdio: ["ignore", "pipe", "pipe"] })
    const stdoutChunks = []
    let logTail = ""
    const appendLog = chunk => {
      logTail += chunk.toString("utf8")
      if (logTail.length > logLimit) logTail = logTail.slice(-logLimit)
    }
    child.stdout.on("data", chunk => {
      if (captureStdout) stdoutChunks.push(chunk)
      else appendLog(chunk)
    })
    child.stderr.on("data", appendLog)
    child.on("error", reject)
    child.on("close", (code, signal) => {
      resolve({
        code: code ?? 1,
        signal,
        stdout: captureStdout ? Buffer.concat(stdoutChunks) : Buffer.alloc(0),
        log: logTail,
      })
    })
  })
}

async function cleanupDir(dir) {
  if (!existsSync(dir)) return
  await runCommand("chmod", ["-R", "u+w", dir], process.env, { captureStdout: false }).catch(() => {})
  rmSync(dir, { recursive: true, force: true })
}

async function apiPost(cfg, path, { headers = {}, body, duplex } = {}) {
  const init = {
    method: "POST",
    headers: {
      Authorization: `Bearer ${cfg.token}`,
      ...headers,
    },
    ...(body !== undefined ? { body } : {}),
    ...(duplex ? { duplex } : {}),
  }
  return fetch(`${cfg.coordinatorUrl}${path}`, init)
}

async function submitRecord(cfg, { key, leaseId, recordId, plan, index, indexHash, archivePath }) {
  const size = statSync(archivePath).size
  const archiveStream = Readable.toWeb(createReadStream(archivePath))
  const frameStream = encodeSubmitFrame({ leaseId, recordId, plan, index, indexHash }, archiveStream)
  const res = await apiPost(cfg, `/internal/submit/${key}`, {
    headers: {
      "Content-Type": SUBMIT_CONTENT_TYPE,
      "X-Archive-Size": String(size),
      ...(leaseId ? { "X-Lease-Id": leaseId } : {}),
    },
    body: frameStream,
    duplex: "half",
  })
  const text = await res.text()
  if (!res.ok) throw Error(`submit ${key} HTTP ${res.status}: ${text}`)
  return JSON.parse(text)
}

async function reportFail(cfg, key, leaseId, error, log) {
  await apiPost(cfg, `/internal/fail/${key}`, {
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ leaseId, error: String(error).slice(0, 500), log: String(log ?? "").slice(-2000) }),
  }).catch(err => console.error(`failed to report failure for ${key}: ${err.message}`))
}

export async function processOnce(cfg) {
  const claimRes = await apiPost(cfg, "/internal/claim")
  if (claimRes.status === 204) return { claimed: false }
  if (!claimRes.ok) throw Error(`claim HTTP ${claimRes.status}: ${await claimRes.text()}`)
  const job = await claimRes.json()
  const { key, entry, leaseId } = job
  if (!hash.test(key) || !entry?.spec || !hash.test(entry?.plan ?? "") || !leaseId) {
    throw Error("malformed claim response")
  }

  mkdirSync(cfg.thornHome, { recursive: true })
  mkdirSync(cfg.workDir, { recursive: true })
  const jobDir = mkdtempSync(join(cfg.workDir, `job-${key.slice(0, 12)}-`))
  const packDir = join(jobDir, "pack")
  mkdirSync(packDir, { recursive: true })

  let leaseLost = false
  const hbTimer = setInterval(async () => {
    try {
      const res = await apiPost(cfg, `/internal/heartbeat/${key}`, {
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ leaseId }),
      })
      if (res.status === 409 || res.status === 410) leaseLost = true
    } catch (err) {
      console.error(`heartbeat error for ${key}: ${err.message}`)
    }
  }, cfg.heartbeatIntervalMs)
  hbTimer.unref?.()

  let logTail = ""
  const env = buildEnv(cfg)
  try {
    const planRun = await runCommand(cfg.thornBin, ["plan", entry.spec, "--json"], env)
    logTail += planRun.log
    if (planRun.code !== 0) {
      const msg = `plan exited ${planRun.code}`
      await reportFail(cfg, key, leaseId, msg, logTail)
      return { claimed: true, key, state: "failed", error: msg }
    }
    const planText = planRun.stdout.toString("utf8")
    if (sha256(planRun.stdout) !== entry.plan) {
      const msg = "plan mismatch"
      await reportFail(cfg, key, leaseId, msg, logTail)
      return { claimed: true, key, state: "failed", error: msg }
    }

    const packRun = await runCommand(cfg.thornBin, ["pack", packDir, entry.spec], env)
    logTail += packRun.log
    if (leaseLost) return { claimed: true, key, state: "lease_lost" }
    if (packRun.code !== 0) {
      const msg = `pack exited ${packRun.code}`
      await reportFail(cfg, key, leaseId, msg, logTail)
      return { claimed: true, key, state: "failed", error: msg }
    }

    const indexHash = packRun.stdout.toString("utf8").trim()
    if (!hash.test(indexHash)) {
      const msg = "bad pack ID"
      await reportFail(cfg, key, leaseId, msg, logTail)
      return { claimed: true, key, state: "failed", error: msg }
    }
    const indexPath = join(packDir, `${indexHash}.json`)
    const indexText = readFileSync(indexPath, "utf8")
    const pack = JSON.parse(indexText)
    const expectedId = `${key}-${entry.spec.split("@")[0]}`
    const record = pack.records?.find(r => r.id === expectedId)
    if (pack.version !== 3 || !record || !hash.test(record.blob)) {
      const msg = "wrong build"
      await reportFail(cfg, key, leaseId, msg, logTail)
      return { claimed: true, key, state: "failed", error: msg }
    }

    const result = await submitRecord(cfg, {
      key,
      leaseId,
      recordId: record.id,
      plan: planText,
      index: indexText,
      indexHash,
      archivePath: join(packDir, `${record.blob}.tar.zst`),
    })

    // Opportunistically publish any missing runtime closure records that are also in approved.json.
    if (cfg.approvedPath && existsSync(cfg.approvedPath)) {
      const approvedCatalog = JSON.parse(readFileSync(cfg.approvedPath, "utf8"))
      const refs = Array.isArray(record.runtime) ? record.runtime : (Array.isArray(record.references) ? record.references : [])
      for (const refId of refs) {
        const depKey = typeof refId === "string" ? refId.slice(0, 64) : ""
        if (!hash.test(depKey) || depKey === key || !Object.hasOwn(approvedCatalog, depKey)) continue
        const depRecord = pack.records.find(r => r.id === refId)
        const depEntry = approvedCatalog[depKey]
        if (!depRecord || !hash.test(depRecord.blob) || !depEntry?.spec || !depEntry?.plan) continue
        try {
          const depPlan = await runCommand(cfg.thornBin, ["plan", depEntry.spec, "--json"], env)
          if (depPlan.code !== 0 || sha256(depPlan.stdout) !== depEntry.plan) continue
          await submitRecord(cfg, {
            key: depKey,
            recordId: depRecord.id,
            plan: depPlan.stdout.toString("utf8"),
            index: indexText,
            indexHash,
            archivePath: join(packDir, `${depRecord.blob}.tar.zst`),
          })
        } catch (err) {
          console.error(`optional closure submit ${depKey} skipped: ${err.message}`)
        }
      }
    }

    return { claimed: true, key, state: result.state }
  } catch (err) {
    await reportFail(cfg, key, leaseId, err.message, logTail)
    return { claimed: true, key, state: "failed", error: err.message }
  } finally {
    clearInterval(hbTimer)
    await cleanupDir(jobDir)
  }
}

async function main() {
  const cfg = loadConfig()
  if (cfg.once) {
    const res = await processOnce(cfg)
    console.log(JSON.stringify(res))
    return
  }

  let stopping = false
  const stop = () => { stopping = true }
  process.on("SIGTERM", stop)
  process.on("SIGINT", stop)

  let backoff = cfg.pollIntervalMs
  while (!stopping) {
    try {
      const res = await processOnce(cfg)
      backoff = cfg.pollIntervalMs
      if (res.claimed) {
        console.log(JSON.stringify(res))
        continue
      }
    } catch (err) {
      console.error(`poll error: ${err.message}`)
      backoff = Math.min(backoff * 2, 60_000)
    }
    if (!stopping) await new Promise(r => setTimeout(r, backoff))
  }
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main().catch(err => {
    console.error(err.message)
    process.exit(1)
  })
}