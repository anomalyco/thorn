// Ephemeral macOS VM runner (via Tart / Apple Virtualization.framework) for
// Thorn's bare-metal darwin-arm64 cache builder.
//
// Security properties (mirroring vm.mjs on Linux KVM):
// - Fresh APFS copy-on-write clone of a pinned base macOS VM per build,
//   unconditionally stopped and deleted in finally.
// - BUILDER_TOKEN and all unrelated host env vars are stripped from tart.
// - Read-only VirtioFS inputs (thorn + registry, job spec, optional warm store).
// - Zero SSH into the guest: a LaunchDaemon baked into the base image runs the
//   job on boot when the `job` share is present, writes a single POSIX ustar
//   archive `out.tar` into the per-job `out` share, and shuts down the VM.
// - Host verifies `out.tar` is a regular non-symlink file and parses it strictly
//   in userspace via extractOutputTar (no host-side extraction of arbitrary
//   guest paths, symlinks, or special files).
import { spawn } from "node:child_process"
import { randomBytes } from "node:crypto"
import {
  cpSync,
  existsSync,
  lstatSync,
  mkdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs"
import { join } from "node:path"
import {
  DEFAULT_VM_TIMEOUT_MS,
  defaultVmMemoryMb,
  extractOutputTar,
  sanitizedEnv,
  validateJobSpec,
} from "./vm.mjs"

const DARWIN_SAFE_PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
const VM_NAME_RE = /^[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,127}$/
const MAX_OUT_TAR_BYTES = 2 * 1024 * 1024 * 1024 + 16 * 1024 * 1024

export function tartEnv({ tartHome, home, tmpDir } = {}) {
  const env = { ...sanitizedEnv(tmpDir), PATH: DARWIN_SAFE_PATH }
  if (tartHome) env.TART_HOME = tartHome
  // macOS 15+ Virtualization.framework requires HOME pointing at the user with
  // an unlocked ~/Library/Keychains/login.keychain-db for its HostKey.
  if (home || tartHome) env.HOME = home || tartHome
  return env
}

export function buildTartRunArgs({
  vmName,
  roDir,
  jobDir,
  outShareDir,
  storeDir = "",
  offline = false,
  softnet = false,
}) {
  const args = [
    "run",
    "--no-graphics",
    "--no-audio",
    "--no-clipboard",
    `--dir=ro:${roDir}:ro`,
    `--dir=job:${jobDir}:ro`,
    `--dir=out:${outShareDir}`,
  ]
  if (storeDir) {
    args.push(`--dir=store:${storeDir}:ro`)
  }
  if (offline) {
    args.push("--net-softnet", "--net-softnet-allow=0.0.0.0/32")
  } else if (softnet) {
    args.push("--net-softnet")
  }
  args.push(vmName)
  return args
}

function runTartHelper(tartBin, args, env, timeoutMs = 120_000) {
  return new Promise((resolve, reject) => {
    const child = spawn(tartBin, args, { env, stdio: ["ignore", "pipe", "pipe"] })
    let out = ""
    const append = chunk => {
      out += chunk.toString("utf8")
      if (out.length > 4096) out = out.slice(-4096)
    }
    child.stdout.on("data", append)
    child.stderr.on("data", append)
    const timer = setTimeout(() => {
      try { child.kill("SIGKILL") } catch {}
    }, timeoutMs)
    timer.unref?.()
    child.on("error", err => {
      clearTimeout(timer)
      reject(err)
    })
    child.on("close", code => {
      clearTimeout(timer)
      if (code === 0) resolve(out)
      else reject(Error(`tart ${args[0]} exited ${code}: ${out.trim()}`))
    })
  })
}

function runTartVm(tartBin, args, { env, timeoutMs, signal, consoleLimit = 16384 }) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      resolve({ code: null, signal: null, timedOut: false, aborted: true, consoleLog: "" })
      return
    }
    const child = spawn(tartBin, args, { env, stdio: ["ignore", "pipe", "pipe"] })
    let consoleLog = ""
    const append = chunk => {
      consoleLog += chunk.toString("utf8")
      if (consoleLog.length > consoleLimit) consoleLog = consoleLog.slice(-consoleLimit)
    }
    child.stdout.on("data", append)
    child.stderr.on("data", append)

    let timedOut = false
    let aborted = false
    let killTimer = null
    let settled = false

    const terminate = () => {
      if (settled) return
      try { child.kill("SIGTERM") } catch {}
      if (!killTimer) {
        killTimer = setTimeout(() => {
          try { child.kill("SIGKILL") } catch {}
        }, 10_000)
        killTimer.unref?.()
      }
    }

    const timeoutTimer = setTimeout(() => {
      timedOut = true
      terminate()
    }, timeoutMs)
    timeoutTimer.unref?.()

    const onAbort = () => {
      aborted = true
      terminate()
    }
    signal?.addEventListener("abort", onAbort, { once: true })

    const cleanup = () => {
      settled = true
      clearTimeout(timeoutTimer)
      if (killTimer) clearTimeout(killTimer)
      signal?.removeEventListener("abort", onAbort)
    }

    child.on("error", err => {
      cleanup()
      reject(err)
    })
    child.on("close", (code, sig) => {
      cleanup()
      resolve({ code, signal: sig, timedOut, aborted, consoleLog })
    })
  })
}

export async function runDarwinVmBuild(cfg, { spec, expectedPlan, platform, jobDir, packDir, signal }) {
  const started = Date.now()
  const job = validateJobSpec({
    spec,
    expectedPlan,
    cores: cfg.cores,
    cache: cfg.thornCache,
    offline: cfg.thornOffline,
    platform,
  })

  const tartBin = cfg.vmTartBin || "tart"
  const baseImage = cfg.vmTartBase || "thorn-macos-base"
  if (!VM_NAME_RE.test(baseImage)) throw Error(`invalid THORN_VM_TART_BASE: ${baseImage}`)
  if (!existsSync(cfg.thornBin)) throw Error(`thorn binary not found: ${cfg.thornBin}`)
  if (!existsSync(cfg.registry)) throw Error(`registry not found: ${cfg.registry}`)

  const vmDir = join(jobDir, "vm")
  const roDir = join(vmDir, "ro")
  const jobShareDir = join(vmDir, "job")
  const outShareDir = join(vmDir, "out-share")
  const outDir = join(jobDir, "vm-out")
  mkdirSync(join(roDir, "bin"), { recursive: true })
  mkdirSync(jobShareDir, { recursive: true })
  mkdirSync(outShareDir, { recursive: true })
  mkdirSync(outDir, { recursive: true })
  mkdirSync(packDir, { recursive: true })

  const env = tartEnv({ tartHome: cfg.vmTartHome, home: cfg.vmHome || process.env.HOME, tmpDir: vmDir })
  const vmName = `thorn-job-${randomBytes(8).toString("hex")}`
  const storeDir = cfg.vmStoreDir && existsSync(cfg.vmStoreDir) ? cfg.vmStoreDir : ""
  let cloned = false

  try {
    cpSync(cfg.thornBin, join(roDir, "bin", "thorn"))
    cpSync(cfg.registry, join(roDir, "registry"), { recursive: true, dereference: false })

    writeFileSync(join(jobShareDir, "spec"), job.spec, { mode: 0o444 })
    writeFileSync(join(jobShareDir, "plan"), job.expectedPlan, { mode: 0o444 })
    writeFileSync(join(jobShareDir, "cores"), job.cores, { mode: 0o444 })
    writeFileSync(join(jobShareDir, "cache"), job.cache, { mode: 0o444 })
    writeFileSync(join(jobShareDir, "offline"), job.offline, { mode: 0o444 })
    if (job.platform) {
      writeFileSync(join(jobShareDir, "platform"), job.platform, { mode: 0o444 })
    }

    await runTartHelper(tartBin, ["clone", baseImage, vmName], env)
    cloned = true

    const memoryMb = cfg.vmMemoryMb || defaultVmMemoryMb()
    await runTartHelper(tartBin, ["set", vmName, "--cpu", job.cores, "--memory", String(memoryMb)], env)

    const args = buildTartRunArgs({
      vmName,
      roDir,
      jobDir: jobShareDir,
      outShareDir,
      storeDir,
      offline: job.offline === "1",
      softnet: Boolean(cfg.vmSoftnet),
    })

    const run = await runTartVm(tartBin, args, {
      env,
      timeoutMs: cfg.vmTimeoutMs || DEFAULT_VM_TIMEOUT_MS,
      signal,
    })

    const durationMs = Date.now() - started
    if (run.aborted || run.timedOut) {
      return {
        status: run.timedOut ? "vm timed out" : "vm aborted",
        planBytes: null,
        indexHash: "",
        log: run.consoleLog,
        consoleLog: run.consoleLog,
        timedOut: run.timedOut,
        aborted: run.aborted,
        exitCode: run.code,
        durationMs,
      }
    }

    const outTar = join(outShareDir, "out.tar")
    if (!existsSync(outTar)) {
      return {
        status: `vm exited ${run.code ?? 1} without output`,
        planBytes: null,
        indexHash: "",
        log: run.consoleLog,
        consoleLog: run.consoleLog,
        timedOut: false,
        aborted: false,
        exitCode: run.code,
        durationMs,
      }
    }
    const st = lstatSync(outTar)
    if (!st.isFile() || st.isSymbolicLink()) {
      throw Error("guest out.tar is not a regular file")
    }
    if (st.size > MAX_OUT_TAR_BYTES) {
      throw Error(`guest out.tar exceeds limit (${st.size})`)
    }

    extractOutputTar(outTar, outDir, { packDir })

    const statusPath = join(outDir, "status")
    const logPath = join(outDir, "build.log")
    const planPath = join(outDir, "plan.json")
    const indexPath = join(outDir, "index")

    const buildLog = existsSync(logPath) ? readFileSync(logPath, "utf8") : ""
    const status = existsSync(statusPath) ? readFileSync(statusPath, "utf8").trim() : ""
    if (!status) {
      return {
        status: `vm exited ${run.code ?? 1} without status`,
        planBytes: null,
        indexHash: "",
        log: [buildLog, run.consoleLog].filter(Boolean).join("\n"),
        consoleLog: run.consoleLog,
        timedOut: false,
        aborted: false,
        exitCode: run.code,
        durationMs,
      }
    }

    return {
      status,
      planBytes: existsSync(planPath) ? readFileSync(planPath) : null,
      indexHash: existsSync(indexPath) ? readFileSync(indexPath, "utf8").trim() : "",
      log: buildLog || run.consoleLog,
      consoleLog: run.consoleLog,
      timedOut: false,
      aborted: false,
      exitCode: run.code,
      durationMs,
    }
  } finally {
    if (cloned) {
      await runTartHelper(tartBin, ["stop", vmName], env, 30_000).catch(() => {})
      await runTartHelper(tartBin, ["delete", vmName], env, 60_000).catch(err => {
        console.error(`failed to delete tart VM ${vmName}: ${err.message}`)
      })
    }
    rmSync(vmDir, { recursive: true, force: true })
  }
}
