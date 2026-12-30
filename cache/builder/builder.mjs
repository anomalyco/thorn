#!/usr/bin/env node
// Outbound-polling bare-metal / ephemeral-CI builder daemon for Thorn's global binary cache.
// Security boundary: holds ZERO signing keys, ZERO R2 credentials, and opens
// ZERO inbound ports. Only talks outbound HTTPS to the Coordinator Worker.
// By default (THORN_BUILDER_VM=1), every build runs in a fresh ephemeral KVM
// microVM that never receives BUILDER_TOKEN and cannot mutate the host store.
import { spawn } from "node:child_process"
import { createHash } from "node:crypto"
import {
  chmodSync,
  createReadStream,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
} from "node:fs"
import { cpus, tmpdir } from "node:os"
import { join } from "node:path"
import { Readable } from "node:stream"
import { pathToFileURL } from "node:url"
import {
  DEFAULT_PLATFORM,
  encodeSubmitFrame,
  maxPartSize,
  maxSingleSubmitSize,
  PLATFORM_RE,
  SUBMIT_CONTENT_TYPE,
} from "../demand/jobs.mjs"
import {
  DEFAULT_OUT_SIZE,
  DEFAULT_SCRATCH_SIZE,
  DEFAULT_VM_TIMEOUT_MS,
  defaultVmMemoryMb,
  runVmBuild,
  sanitizedEnv,
} from "./vm.mjs"
import { runDarwinVmBuild } from "./vm-darwin.mjs"

export const DEFAULT_UPLOAD_PART_BYTES = 32 * 1024 * 1024 // 32 MiB (>= 5 MiB R2 min, < 100 MB CF Pro cap)
export const DEFAULT_UPLOAD_THRESHOLD_BYTES = maxSingleSubmitSize // 50 MiB
export const DEFAULT_MAX_JOBS = 10

const hash = /^[a-f0-9]{64}$/
const sha256 = data => createHash("sha256").update(data).digest("hex")
const isWindows = process.platform === "win32"

function parseVmFlag(raw) {
  if (raw === undefined || raw === "" || raw === "1") return true
  if (raw === "0") return false
  throw Error(`invalid THORN_BUILDER_VM value: ${JSON.stringify(raw)} (expected 0 or 1)`)
}

function parseVmBackend(raw) {
  if (raw === undefined || raw === "") return process.platform === "darwin" ? "tart" : "qemu"
  if (raw === "qemu" || raw === "tart") return raw
  throw Error(`invalid THORN_VM_BACKEND value: ${JSON.stringify(raw)} (expected qemu or tart)`)
}

function parsePlatforms(raw) {
  if (raw === undefined || raw.trim() === "") return [DEFAULT_PLATFORM]
  const list = [...new Set(raw.split(",").map(s => s.trim()).filter(Boolean))]
  if (list.length === 0 || !list.every(p => PLATFORM_RE.test(p))) {
    throw Error(`invalid THORN_BUILDER_PLATFORMS value: ${JSON.stringify(raw)}`)
  }
  return list
}

function parseMaxJobs(argv) {
  let raw
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--max-jobs") {
      raw = argv[++i]
      if (raw === undefined) throw Error("missing value for --max-jobs")
    } else if (argv[i].startsWith("--max-jobs=")) {
      raw = argv[i].slice("--max-jobs=".length)
    }
  }
  if (raw === undefined) return DEFAULT_MAX_JOBS
  const n = Number(raw)
  if (!Number.isSafeInteger(n) || n < 1) {
    throw Error(`invalid --max-jobs value: ${JSON.stringify(raw)}`)
  }
  return n
}

function parsePositiveInt(raw, fallback, name, { min = 1, max = Number.MAX_SAFE_INTEGER } = {}) {
  if (raw === undefined || raw === "") return fallback
  const n = Number(raw)
  if (!Number.isSafeInteger(n) || n < min || n > max) {
    throw Error(`invalid ${name} value: ${JSON.stringify(raw)}`)
  }
  return n
}

export function loadConfig(env = process.env, argv = process.argv.slice(2)) {
  const coordinatorUrl = (env.COORDINATOR_URL ?? "").replace(/\/+$/, "")
  const token = env.BUILDER_TOKEN ?? ""
  if (!coordinatorUrl) throw Error("COORDINATOR_URL is required")
  if (!token) throw Error("BUILDER_TOKEN is required")
  const defaultBase = isWindows
    ? join(env.LOCALAPPDATA || tmpdir(), "thorn-builder")
    : "/var/lib/thorn-builder"
  const defaultBin = join(defaultBase, "bin", isWindows ? "thorn.exe" : "thorn")
  return {
    once: argv.includes("--once"),
    drain: argv.includes("--drain"),
    maxJobs: parseMaxJobs(argv),
    coordinatorUrl,
    token,
    platforms: parsePlatforms(env.THORN_BUILDER_PLATFORMS),
    thornBin: env.THORN_BIN || defaultBin,
    registry: env.THORN_REGISTRY || join(defaultBase, "registry"),
    thornHome: env.THORN_HOME || join(defaultBase, "store"),
    workDir: env.THORN_WORK_DIR || join(defaultBase, "work"),
    cores: env.THORN_CORES || String(Math.max(1, cpus().length)),
    thornCache: env.THORN_CACHE ?? "1",
    thornOffline: env.THORN_OFFLINE,
    approvedPath: env.APPROVED_JSON || "",
    pollIntervalMs: Number(env.POLL_INTERVAL_MS || 5000),
    heartbeatIntervalMs: Number(env.HEARTBEAT_INTERVAL_MS || 60000),
    uploadPartBytes: parsePositiveInt(env.THORN_UPLOAD_PART_BYTES, DEFAULT_UPLOAD_PART_BYTES, "THORN_UPLOAD_PART_BYTES", {
      min: 1,
      max: maxPartSize,
    }),
    uploadThresholdBytes: parsePositiveInt(
      env.THORN_UPLOAD_THRESHOLD_BYTES,
      DEFAULT_UPLOAD_THRESHOLD_BYTES,
      "THORN_UPLOAD_THRESHOLD_BYTES",
      { min: 0 },
    ),
    vm: parseVmFlag(env.THORN_BUILDER_VM),
    vmBackend: parseVmBackend(env.THORN_VM_BACKEND),
    vmQemuBin: env.THORN_VM_QEMU || "qemu-system-x86_64",
    vmTartBin: env.THORN_VM_TART || "tart",
    vmTartHome: env.THORN_VM_TART_HOME || join(defaultBase, "tart"),
    vmTartBase: env.THORN_VM_TART_BASE || "thorn-macos-base",
    vmStoreDir: env.THORN_VM_STORE_DIR || "",
    vmSoftnet: env.THORN_VM_SOFTNET === "1",
    vmKernel: env.THORN_VM_KERNEL || join(defaultBase, "vm", "vmlinuz"),
    vmInitrd: env.THORN_VM_INITRD || join(defaultBase, "vm", "initrd.img"),
    vmRoImage: env.THORN_VM_RO_IMAGE || "",
    vmStoreImage: env.THORN_VM_STORE_IMAGE || "",
    vmMemoryMb: Number(env.THORN_VM_MEMORY_MB || defaultVmMemoryMb()),
    vmScratchSize: env.THORN_VM_SCRATCH_SIZE || DEFAULT_SCRATCH_SIZE,
    vmOutSize: env.THORN_VM_OUT_SIZE || DEFAULT_OUT_SIZE,
    vmTimeoutMs: Number(env.THORN_VM_TIMEOUT_MS || DEFAULT_VM_TIMEOUT_MS),
  }
}

function buildEnv(cfg) {
  const env = {
    PATH: process.env.PATH || (isWindows ? "" : "/usr/local/bin:/usr/bin:/bin"),
    HOME: cfg.thornHome,
    THORN_HOME: cfg.thornHome,
    THORN_REGISTRY: cfg.registry,
    THORN_CORES: cfg.cores,
    THORN_CACHE: cfg.thornCache,
  }
  if (isWindows) {
    // Forward only minimal Windows runtime variables required for DLL/TLS/temp
    // resolution; never forward BUILDER_TOKEN, AWS_*, or unrelated host env.
    for (const k of ["SystemRoot", "WINDIR", "COMSPEC", "PATHEXT", "LOCALAPPDATA", "APPDATA", "HOMEDRIVE", "HOMEPATH", "NUMBER_OF_PROCESSORS"]) {
      if (process.env[k] !== undefined) env[k] = process.env[k]
    }
    const tmp = process.env.TEMP || process.env.TMP || tmpdir()
    env.USERPROFILE = cfg.thornHome
    env.TEMP = tmp
    env.TMP = tmp
  }
  if (cfg.thornOffline !== undefined) env.THORN_OFFLINE = cfg.thornOffline
  return env
}

// Spawn a child process asynchronously so the event loop can continue sending heartbeats.
function runCommand(bin, args, env, { captureStdout = true, logLimit = 8192 } = {}) {
  return new Promise((resolvePromise, reject) => {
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
      resolvePromise({
        code: code ?? 1,
        signal,
        stdout: captureStdout ? Buffer.concat(stdoutChunks) : Buffer.alloc(0),
        log: logTail,
      })
    })
  })
}

function clearReadOnlyRecursive(dir) {
  const stack = [dir]
  while (stack.length > 0) {
    const cur = stack.pop()
    let st
    try { st = lstatSync(cur) } catch { continue }
    if (st.isSymbolicLink()) continue
    try { chmodSync(cur, st.isDirectory() ? 0o700 : 0o600) } catch {}
    if (st.isDirectory()) {
      try {
        for (const name of readdirSync(cur)) stack.push(join(cur, name))
      } catch {}
    }
  }
}

async function cleanupDir(dir) {
  if (!existsSync(dir)) return
  if (!isWindows) {
    await runCommand("chmod", ["-R", "u+w", dir], sanitizedEnv(), { captureStdout: false }).catch(() => {})
  }
  try {
    rmSync(dir, { recursive: true, force: true, maxRetries: 3, retryDelay: 100 })
  } catch {
    clearReadOnlyRecursive(dir)
    rmSync(dir, { recursive: true, force: true, maxRetries: 3, retryDelay: 100 })
  }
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

async function submitRecordMultipart(cfg, { key, leaseId, recordId, plan, index, indexHash, archivePath, size }) {
  const partBytes = cfg.uploadPartBytes || DEFAULT_UPLOAD_PART_BYTES
  const partCount = Math.ceil(size / partBytes)
  const initRes = await apiPost(cfg, `/internal/submit/${key}/init`, {
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ leaseId, recordId, plan, index, indexHash, archiveSize: size, partCount }),
  })
  const initText = await initRes.text()
  if (!initRes.ok) throw Error(`submit init ${key} HTTP ${initRes.status}: ${initText}`)
  const initData = JSON.parse(initText)
  if (initData.state === "exists") return initData
  const { uploadId } = initData
  if (!uploadId) throw Error(`submit init ${key} missing uploadId`)

  try {
    for (let partNumber = 1; partNumber <= partCount; partNumber++) {
      const start = (partNumber - 1) * partBytes
      const end = Math.min(start + partBytes, size) - 1
      const partSize = end - start + 1
      const partStream = Readable.toWeb(createReadStream(archivePath, { start, end }))
      const partRes = await apiPost(cfg, `/internal/submit/${key}/part/${partNumber}`, {
        headers: {
          "Content-Type": "application/octet-stream",
          "X-Upload-Id": uploadId,
          "X-Part-Size": String(partSize),
          "Content-Length": String(partSize),
          ...(leaseId ? { "X-Lease-Id": leaseId } : {}),
        },
        body: partStream,
        duplex: "half",
      })
      const partText = await partRes.text()
      if (!partRes.ok) throw Error(`submit part ${partNumber}/${partCount} ${key} HTTP ${partRes.status}: ${partText}`)
    }

    const completeRes = await apiPost(cfg, `/internal/submit/${key}/complete`, {
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ uploadId, leaseId }),
    })
    const completeText = await completeRes.text()
    if (!completeRes.ok) throw Error(`submit complete ${key} HTTP ${completeRes.status}: ${completeText}`)
    return JSON.parse(completeText)
  } catch (err) {
    await apiPost(cfg, `/internal/submit/${key}/abort`, {
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ uploadId, leaseId }),
    }).catch(() => {})
    throw err
  }
}

async function submitRecord(cfg, { key, leaseId, recordId, plan, index, indexHash, archivePath }) {
  const size = statSync(archivePath).size
  const threshold = cfg.uploadThresholdBytes ?? DEFAULT_UPLOAD_THRESHOLD_BYTES
  if (size > threshold) {
    return submitRecordMultipart(cfg, { key, leaseId, recordId, plan, index, indexHash, archivePath, size })
  }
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

export async function processOnce(cfg, { signal } = {}) {
  const platforms = cfg.platforms?.length ? cfg.platforms : [DEFAULT_PLATFORM]
  const claimRes = await apiPost(cfg, "/internal/claim", {
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ platforms }),
  })
  if (claimRes.status === 204) return { claimed: false }
  if (!claimRes.ok) throw Error(`claim HTTP ${claimRes.status}: ${await claimRes.text()}`)
  const job = await claimRes.json()
  const { key, entry, leaseId } = job
  if (!hash.test(key) || !entry?.spec || !hash.test(entry?.plan ?? "") || !leaseId) {
    throw Error("malformed claim response")
  }
  if (entry.platform !== undefined && entry.platform !== "" &&
      (typeof entry.platform !== "string" || !PLATFORM_RE.test(entry.platform))) {
    throw Error("malformed claim response: invalid platform")
  }
  const targetPlatform = entry.platform || ""

  if (!cfg.vm) mkdirSync(cfg.thornHome, { recursive: true })
  mkdirSync(cfg.workDir, { recursive: true })
  const jobDir = mkdtempSync(join(cfg.workDir, `job-${key.slice(0, 12)}-`))
  const packDir = join(jobDir, "pack")
  mkdirSync(packDir, { recursive: true })

  const jobAbort = new AbortController()
  const onParentAbort = () => jobAbort.abort()
  if (signal?.aborted) jobAbort.abort()
  else signal?.addEventListener("abort", onParentAbort, { once: true })

  let leaseLost = false
  const hbTimer = setInterval(async () => {
    try {
      const res = await apiPost(cfg, `/internal/heartbeat/${key}`, {
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ leaseId }),
      })
      if (res.status === 409 || res.status === 410) {
        leaseLost = true
        jobAbort.abort()
      }
    } catch (err) {
      console.error(`heartbeat error for ${key}: ${err.message}`)
    }
  }, cfg.heartbeatIntervalMs)
  hbTimer.unref?.()

  let logTail = ""
  const env = buildEnv(cfg)
  try {
    let planText
    let indexHash

    if (cfg.vm) {
      const runner = cfg.vmBackend === "tart" ? runDarwinVmBuild : runVmBuild
      const vmRes = await runner(cfg, {
        spec: entry.spec,
        expectedPlan: entry.plan,
        platform: targetPlatform,
        jobDir,
        packDir,
        signal: jobAbort.signal,
      })
      logTail = vmRes.log
      if (leaseLost) return { claimed: true, key, state: "lease_lost" }
      // On daemon shutdown, leave the lease to expire instead of triggering a 7-day cooldown.
      if (signal?.aborted) return { claimed: true, key, state: "aborted" }
      if (vmRes.status !== "ok") {
        await reportFail(cfg, key, leaseId, vmRes.status, logTail)
        return { claimed: true, key, state: "failed", error: vmRes.status }
      }
      // Independently re-verify the guest's plan digest on the host.
      if (!vmRes.planBytes || sha256(vmRes.planBytes) !== entry.plan) {
        const msg = "plan mismatch"
        await reportFail(cfg, key, leaseId, msg, logTail)
        return { claimed: true, key, state: "failed", error: msg }
      }
      planText = vmRes.planBytes.toString("utf8")
      indexHash = vmRes.indexHash
    } else {
      const planArgs = ["plan", entry.spec, "--json"]
      if (targetPlatform) planArgs.push("--platform", targetPlatform)
      const planRun = await runCommand(cfg.thornBin, planArgs, env)
      logTail += planRun.log
      if (planRun.code !== 0) {
        const msg = `plan exited ${planRun.code}`
        await reportFail(cfg, key, leaseId, msg, logTail)
        return { claimed: true, key, state: "failed", error: msg }
      }
      planText = planRun.stdout.toString("utf8")
      if (sha256(planRun.stdout) !== entry.plan) {
        const msg = "plan mismatch"
        await reportFail(cfg, key, leaseId, msg, logTail)
        return { claimed: true, key, state: "failed", error: msg }
      }

      const packArgs = ["pack", packDir, entry.spec]
      if (targetPlatform) packArgs.push("--platform", targetPlatform)
      const packRun = await runCommand(cfg.thornBin, packArgs, env)
      logTail += packRun.log
      if (leaseLost) return { claimed: true, key, state: "lease_lost" }
      if (packRun.code !== 0) {
        const msg = `pack exited ${packRun.code}`
        await reportFail(cfg, key, leaseId, msg, logTail)
        return { claimed: true, key, state: "failed", error: msg }
      }
      indexHash = packRun.stdout.toString("utf8").trim()
    }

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

    // In direct mode only, opportunistically publish missing runtime closure records
    // that are also in approved.json. Skipped in VM mode so recipe JS never runs on
    // the host and a compromised build of package A cannot submit a dependency B.
    if (!cfg.vm && cfg.approvedPath && existsSync(cfg.approvedPath)) {
      const approvedCatalog = JSON.parse(readFileSync(cfg.approvedPath, "utf8"))
      const refs = Array.isArray(record.runtime) ? record.runtime : (Array.isArray(record.references) ? record.references : [])
      for (const refId of refs) {
        const depKey = typeof refId === "string" ? refId.slice(0, 64) : ""
        if (!hash.test(depKey) || depKey === key || !Object.hasOwn(approvedCatalog, depKey)) continue
        const depRecord = pack.records.find(r => r.id === refId)
        const depEntry = approvedCatalog[depKey]
        if (!depRecord || !hash.test(depRecord.blob) || !depEntry?.spec || !depEntry?.plan) continue
        try {
          const depPlanArgs = ["plan", depEntry.spec, "--json"]
          if (depEntry.platform && PLATFORM_RE.test(depEntry.platform)) {
            depPlanArgs.push("--platform", depEntry.platform)
          }
          const depPlan = await runCommand(cfg.thornBin, depPlanArgs, env)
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
    if (leaseLost) return { claimed: true, key, state: "lease_lost" }
    if (signal?.aborted) return { claimed: true, key, state: "aborted" }
    await reportFail(cfg, key, leaseId, err.message, logTail)
    return { claimed: true, key, state: "failed", error: err.message }
  } finally {
    clearInterval(hbTimer)
    signal?.removeEventListener("abort", onParentAbort)
    await cleanupDir(jobDir)
  }
}

function sleep(ms, signal) {
  return new Promise(resolvePromise => {
    if (signal?.aborted) return resolvePromise()
    const onAbort = () => {
      clearTimeout(timer)
      resolvePromise()
    }
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", onAbort)
      resolvePromise()
    }, ms)
    signal?.addEventListener("abort", onAbort, { once: true })
  })
}

async function main() {
  const cfg = loadConfig()
  const shutdown = new AbortController()
  const stop = () => shutdown.abort()
  process.on("SIGTERM", stop)
  process.on("SIGINT", stop)

  if (cfg.once) {
    const res = await processOnce(cfg, { signal: shutdown.signal })
    console.log(JSON.stringify(res))
    return
  }

  if (cfg.drain) {
    let processed = 0
    while (!shutdown.signal.aborted && processed < cfg.maxJobs) {
      const res = await processOnce(cfg, { signal: shutdown.signal })
      if (!res.claimed) break
      processed += 1
      console.log(JSON.stringify(res))
    }
    return
  }

  let backoff = cfg.pollIntervalMs
  while (!shutdown.signal.aborted) {
    try {
      const res = await processOnce(cfg, { signal: shutdown.signal })
      backoff = cfg.pollIntervalMs
      if (res.claimed) {
        console.log(JSON.stringify(res))
        continue
      }
    } catch (err) {
      console.error(`poll error: ${err.message}`)
      backoff = Math.min(backoff * 2, 60_000)
    }
    if (!shutdown.signal.aborted) await sleep(backoff, shutdown.signal)
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  main().catch(err => {
    console.error(err.message)
    process.exit(1)
  })
}
