// Ephemeral KVM microVM runner for Thorn's bare-metal cache builder.
//
// Security properties:
// - Fresh Linux kernel VM per build (qemu-system-x86_64 -enable-kvm -no-reboot).
// - BUILDER_TOKEN and all unrelated host env vars are stripped from QEMU and helpers.
// - Read-only virtio-blk inputs (thorn + registry, job spec, optional warm store).
// - Fresh sparse disposable scratch ext4 disk, deleted unconditionally in finally.
// - Guest outputs are streamed as a raw POSIX ustar archive to a dedicated
//   virtio-blk device and parsed strictly in userspace here: the host kernel
//   NEVER mounts a guest-written filesystem, and zero sudo is required.
// - Guest overlayfs upperdir is NEVER copied back to the host.
import { spawn } from "node:child_process"
import {
  closeSync,
  constants as fsConstants,
  cpSync,
  existsSync,
  fstatSync,
  ftruncateSync,
  lstatSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  readSync,
  rmSync,
  writeFileSync,
  writeSync,
} from "node:fs"
import { totalmem } from "node:os"
import { join } from "node:path"
import { limit as defaultJobLimit, PLATFORM_RE } from "../demand/jobs.mjs"

export const DEFAULT_VM_TIMEOUT_MS = defaultJobLimit
export const DEFAULT_SCRATCH_SIZE = "64G"
export const DEFAULT_OUT_SIZE = "4G"

const SAFE_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
const HASH_RE = /^[a-f0-9]{64}$/
const SPEC_RE = /^[a-z][a-z0-9-]*(?:@[0-9]+\.[0-9]+\.[0-9]+)?$/
const CORES_RE = /^[1-9][0-9]*$/
const SIZE_RE = /^([1-9][0-9]*)([KMG])$/i
const PACK_JSON_RE = /^pack\/([a-f0-9]{64})\.json$/
const PACK_BLOB_RE = /^pack\/([a-f0-9]{64})\.tar\.zst$/

const DEFAULT_LIMITS = {
  status: 4 * 1024,
  "plan.json": 16 * 1024 * 1024,
  index: 256,
  "build.log": 1024 * 1024,
  packJson: 8 * 1024 * 1024,
  packBlob: 1024 * 1024 * 1024,
  totalBytes: 2 * 1024 * 1024 * 1024,
  maxEntries: 256,
}

export function defaultVmMemoryMb(totalBytes = totalmem()) {
  const totalMb = Math.floor(totalBytes / (1024 * 1024))
  return Math.max(2048, Math.floor(totalMb * 0.75))
}

// Minimal environment for QEMU and disk-prep helpers. Never forwards process.env.
export function sanitizedEnv(tmpDir) {
  const env = { PATH: SAFE_PATH }
  if (tmpDir) env.TMPDIR = tmpDir
  return env
}

export function parseSizeBytes(spec) {
  const m = SIZE_RE.exec(String(spec ?? "").trim())
  if (!m) throw Error(`invalid disk size: ${spec}`)
  const n = Number(m[1])
  const unit = m[2].toUpperCase()
  const mult = unit === "K" ? 1024 : unit === "M" ? 1024 ** 2 : 1024 ** 3
  return n * mult
}

export function validateJobSpec({ spec, expectedPlan, cores, cache, offline, platform }) {
  if (typeof spec !== "string" || !SPEC_RE.test(spec)) {
    throw Error(`invalid job spec: ${spec}`)
  }
  if (typeof expectedPlan !== "string" || !HASH_RE.test(expectedPlan)) {
    throw Error("invalid expected plan hash")
  }
  const coresStr = String(cores ?? "")
  if (!CORES_RE.test(coresStr) || Number(coresStr) > 512) {
    throw Error(`invalid VM cores: ${cores}`)
  }
  let platformStr = ""
  if (platform !== undefined && platform !== null && platform !== "") {
    if (typeof platform !== "string" || !PLATFORM_RE.test(platform)) {
      throw Error(`invalid job platform: ${platform}`)
    }
    platformStr = platform
  }
  const cacheStr = String(cache ?? "1") === "0" ? "0" : "1"
  const offlineStr = offline === true || String(offline ?? "") === "1" ? "1" : "0"
  return { spec, expectedPlan, cores: coresStr, cache: cacheStr, offline: offlineStr, platform: platformStr }
}

function createSparseFile(path, sizeBytes) {
  const fd = openSync(path, fsConstants.O_CREAT | fsConstants.O_TRUNC | fsConstants.O_WRONLY, 0o600)
  try {
    ftruncateSync(fd, sizeBytes)
  } finally {
    closeSync(fd)
  }
}

function dirSizeBytes(dir) {
  let total = 0
  let entries = 0
  const stack = [dir]
  while (stack.length > 0) {
    const cur = stack.pop()
    for (const name of readdirSync(cur)) {
      const full = join(cur, name)
      const st = lstatSync(full)
      entries += 1
      if (st.isDirectory()) stack.push(full)
      else if (st.isFile()) total += Math.max(4096, Math.ceil(st.size / 4096) * 4096)
      else total += 4096
    }
  }
  return { total, entries }
}

function runHelper(bin, args, tmpDir) {
  return new Promise((resolve, reject) => {
    const child = spawn(bin, args, {
      env: sanitizedEnv(tmpDir),
      stdio: ["ignore", "pipe", "pipe"],
    })
    let stderr = ""
    child.stderr.on("data", c => {
      stderr += c.toString("utf8")
      if (stderr.length > 8192) stderr = stderr.slice(-8192)
    })
    child.on("error", reject)
    child.on("close", code => {
      if (code === 0) resolve()
      else reject(Error(`${bin} exited ${code}: ${stderr.trim()}`))
    })
  })
}

async function buildExt4FromDir(srcDir, imgPath, tmpDir, minMb = 8) {
  const { total, entries } = dirSizeBytes(srcDir)
  const dataMb = Math.ceil(total / (1024 * 1024))
  const sizeMb = Math.max(minMb, dataMb + Math.ceil(dataMb * 0.35) + 32)
  const inodes = Math.max(1024, entries * 2 + 512)
  await runHelper(
    "mkfs.ext4",
    ["-q", "-F", "-O", "^has_journal", "-E", "root_owner=0:0", "-m", "0", "-N", String(inodes), "-d", srcDir, imgPath, `${sizeMb}M`],
    tmpDir,
  )
}

export function buildQemuArgs({
  kernel,
  initrd,
  cores,
  memoryMb,
  roImage,
  jobImage,
  storeImage,
  scratchImage,
  outImage,
  offline = false,
}) {
  const args = [
    "-enable-kvm",
    "-machine", "pc,accel=kvm,usb=off",
    "-cpu", "host",
    "-smp", String(cores),
    "-m", String(memoryMb),
    "-nodefaults",
    "-no-user-config",
    "-nographic",
    "-no-reboot",
    "-serial", "stdio",
    "-monitor", "none",
    "-kernel", kernel,
    "-initrd", initrd,
    "-append", "console=ttyS0 quiet panic=-1 oops=panic init=/init net.ifnames=0 biosdevname=0",
    "-device", "virtio-rng-pci",
  ]

  if (!offline) {
    args.push(
      "-netdev", "user,id=net0,ipv6=off",
      "-device", "virtio-net-pci,netdev=net0",
    )
  }

  args.push(
    "-drive", `file=${roImage},if=none,id=ro,format=raw,readonly=on`,
    "-device", "virtio-blk-pci,drive=ro,serial=thorn-ro",
    "-drive", `file=${jobImage},if=none,id=job,format=raw,readonly=on`,
    "-device", "virtio-blk-pci,drive=job,serial=thorn-job",
  )

  if (storeImage) {
    args.push(
      "-drive", `file=${storeImage},if=none,id=store,format=raw,readonly=on`,
      "-device", "virtio-blk-pci,drive=store,serial=thorn-store",
    )
  }

  args.push(
    "-drive", `file=${scratchImage},if=none,id=scratch,format=raw,cache=unsafe,discard=unmap`,
    "-device", "virtio-blk-pci,drive=scratch,serial=thorn-scratch",
    "-drive", `file=${outImage},if=none,id=out,format=raw,cache=writeback`,
    "-device", "virtio-blk-pci,drive=out,serial=thorn-out",
  )

  return args
}

function isZeroBlock(buf) {
  for (let i = 0; i < 512; i++) {
    if (buf[i] !== 0) return false
  }
  return true
}

function readCString(buf, start, len) {
  let end = start
  const max = start + len
  while (end < max && buf[end] !== 0) end++
  return buf.subarray(start, end).toString("utf8")
}

function parseOctal(buf, start, len) {
  const raw = readCString(buf, start, len).trim()
  if (!raw) return 0
  if (!/^[0-7]+$/.test(raw)) throw Error(`invalid tar octal field: ${JSON.stringify(raw)}`)
  return parseInt(raw, 8)
}

function verifyTarChecksum(header) {
  const expected = parseOctal(header, 148, 8)
  let unsignedSum = 0
  let signedSum = 0
  for (let i = 0; i < 512; i++) {
    const b = (i >= 148 && i < 156) ? 0x20 : header[i]
    unsignedSum += b
    signedSum += b < 128 ? b : b - 256
  }
  if (unsignedSum !== expected && signedSum !== expected) {
    throw Error("invalid tar header checksum")
  }
}

function allowedFileLimit(relPath, limits) {
  if (relPath === "status") return limits.status
  if (relPath === "plan.json") return limits["plan.json"]
  if (relPath === "index") return limits.index
  if (relPath === "build.log") return limits["build.log"]
  if (PACK_JSON_RE.test(relPath)) return limits.packJson
  if (PACK_BLOB_RE.test(relPath)) return limits.packBlob
  return null
}

function readExact(fd, buf, length, pos) {
  let offset = 0
  while (offset < length) {
    const n = readSync(fd, buf, offset, length - offset, pos + offset)
    if (n === 0) return offset
    offset += n
  }
  return offset
}

// Extract an allowlisted subset of regular files from a raw POSIX ustar image.
// Stops at the first 512-byte zero block so sparse trailing space is never read.
export function extractOutputTar(imagePath, destDir, options = {}) {
  const limits = { ...DEFAULT_LIMITS, ...options.limits }
  const packDir = options.packDir || join(destDir, "pack")
  mkdirSync(destDir, { recursive: true })
  mkdirSync(packDir, { recursive: true })

  const fd = openSync(imagePath, fsConstants.O_RDONLY | fsConstants.O_NOFOLLOW)
  const fileStat = fstatSync(fd)
  if (!fileStat.isFile()) {
    closeSync(fd)
    throw Error("output tar is not a regular file")
  }
  const fileSize = fileStat.size
  const header = Buffer.alloc(512)
  const copyBuf = Buffer.alloc(1024 * 1024)
  const seen = new Set()
  const extracted = []
  let pos = 0
  let totalBytes = 0
  let entries = 0

  try {
    while (pos + 512 <= fileSize) {
      const got = readExact(fd, header, 512, pos)
      if (got < 512) throw Error("truncated tar header")
      pos += 512
      if (isZeroBlock(header)) break

      entries += 1
      if (entries > limits.maxEntries) throw Error(`tar entry limit exceeded (${limits.maxEntries})`)

      verifyTarChecksum(header)

      const name = readCString(header, 0, 100)
      const prefix = readCString(header, 345, 155)
      if (prefix) throw Error("unexpected tar path prefix")
      if (!name || name.startsWith("/") || name.includes("\\") || name.includes("\0")) {
        throw Error(`disallowed tar path: ${JSON.stringify(name)}`)
      }

      let rel = name
      while (rel.startsWith("./")) rel = rel.slice(2)
      rel = rel.replace(/\/+$/, "")
      if (rel.split("/").some(seg => seg === "..")) {
        throw Error(`tar path traversal rejected: ${JSON.stringify(name)}`)
      }

      const typeByte = header[156]
      const typeFlag = typeByte === 0 ? "0" : String.fromCharCode(typeByte)
      const size = parseOctal(header, 124, 12)
      if (!Number.isSafeInteger(size) || size < 0) throw Error("invalid tar entry size")

      if (typeFlag === "5") {
        if (rel !== "" && rel !== "." && rel !== "pack") {
          throw Error(`disallowed tar directory: ${JSON.stringify(name)}`)
        }
        if (size !== 0) throw Error("non-zero tar directory size")
        continue
      }

      if (typeFlag !== "0") {
        throw Error(`disallowed tar entry type '${typeFlag}' for ${JSON.stringify(name)}`)
      }

      const maxFile = allowedFileLimit(rel, limits)
      if (maxFile === null) throw Error(`disallowed tar file: ${JSON.stringify(name)}`)
      if (seen.has(rel)) throw Error(`duplicate tar entry: ${rel}`)
      if (size > maxFile) throw Error(`tar entry ${rel} exceeds limit (${size} > ${maxFile})`)
      totalBytes += size
      if (totalBytes > limits.totalBytes) throw Error("tar total size limit exceeded")

      const padded = Math.ceil(size / 512) * 512
      if (pos + padded > fileSize) throw Error(`truncated tar entry: ${rel}`)

      const outPath = rel.startsWith("pack/")
        ? join(packDir, rel.slice("pack/".length))
        : join(destDir, rel)
      const outFd = openSync(
        outPath,
        fsConstants.O_CREAT | fsConstants.O_EXCL | fsConstants.O_WRONLY | fsConstants.O_NOFOLLOW,
        0o600,
      )
      try {
        let remaining = size
        let cur = pos
        while (remaining > 0) {
          const chunk = Math.min(copyBuf.length, remaining)
          const n = readExact(fd, copyBuf, chunk, cur)
          if (n < chunk) throw Error(`truncated tar payload: ${rel}`)
          let written = 0
          while (written < n) {
            written += writeSync(outFd, copyBuf, written, n - written)
          }
          cur += n
          remaining -= n
        }
      } finally {
        closeSync(outFd)
      }

      seen.add(rel)
      extracted.push(rel)
      pos += padded
    }
  } finally {
    closeSync(fd)
  }

  return extracted
}

function runQemu(qemuBin, args, { tmpDir, timeoutMs, signal, consoleLimit = 16384 }) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      resolve({ code: null, signal: null, timedOut: false, aborted: true, consoleLog: "" })
      return
    }

    const child = spawn(qemuBin, args, {
      env: sanitizedEnv(tmpDir),
      stdio: ["ignore", "pipe", "pipe"],
    })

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
        }, 5000)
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

export async function runVmBuild(cfg, { spec, expectedPlan, platform, jobDir, packDir, signal }) {
  const started = Date.now()
  const job = validateJobSpec({
    spec,
    expectedPlan,
    cores: cfg.cores,
    cache: cfg.thornCache,
    offline: cfg.thornOffline,
    platform,
  })

  if (!existsSync(cfg.vmKernel)) throw Error(`VM kernel not found: ${cfg.vmKernel}`)
  if (!existsSync(cfg.vmInitrd)) throw Error(`VM initrd not found: ${cfg.vmInitrd}`)
  if (!cfg.vmRoImage) {
    if (!existsSync(cfg.thornBin)) throw Error(`thorn binary not found: ${cfg.thornBin}`)
    if (!existsSync(cfg.registry)) throw Error(`registry not found: ${cfg.registry}`)
  } else if (!existsSync(cfg.vmRoImage)) {
    throw Error(`VM ro image not found: ${cfg.vmRoImage}`)
  }

  const vmDir = join(jobDir, "vm")
  const outDir = join(jobDir, "vm-out")
  mkdirSync(vmDir, { recursive: true })
  mkdirSync(outDir, { recursive: true })
  mkdirSync(packDir, { recursive: true })

  const roImage = cfg.vmRoImage || join(vmDir, "ro.img")
  const jobImage = join(vmDir, "job.img")
  const scratchImage = join(vmDir, "scratch.img")
  const outImage = join(vmDir, "out.img")
  const storeImage = cfg.vmStoreImage && existsSync(cfg.vmStoreImage) ? cfg.vmStoreImage : ""

  try {
    if (!cfg.vmRoImage) {
      const roStage = join(vmDir, "ro-stage")
      mkdirSync(join(roStage, "bin"), { recursive: true })
      cpSync(cfg.thornBin, join(roStage, "bin", "thorn"))
      cpSync(cfg.registry, join(roStage, "registry"), { recursive: true, dereference: false })
      await buildExt4FromDir(roStage, roImage, vmDir, 64)
      rmSync(roStage, { recursive: true, force: true })
    }

    const jobStage = join(vmDir, "job-stage")
    mkdirSync(jobStage, { recursive: true })
    writeFileSync(join(jobStage, "spec"), job.spec, { mode: 0o444 })
    writeFileSync(join(jobStage, "plan"), job.expectedPlan, { mode: 0o444 })
    writeFileSync(join(jobStage, "cores"), job.cores, { mode: 0o444 })
    writeFileSync(join(jobStage, "cache"), job.cache, { mode: 0o444 })
    writeFileSync(join(jobStage, "offline"), job.offline, { mode: 0o444 })
    if (job.platform) {
      writeFileSync(join(jobStage, "platform"), job.platform, { mode: 0o444 })
    }
    await runHelper(
      "mkfs.ext4",
      ["-q", "-F", "-O", "^has_journal", "-E", "root_owner=0:0", "-m", "0", "-d", jobStage, jobImage, "4M"],
      vmDir,
    )
    rmSync(jobStage, { recursive: true, force: true })

    createSparseFile(scratchImage, parseSizeBytes(cfg.vmScratchSize || DEFAULT_SCRATCH_SIZE))
    await runHelper(
      "mkfs.ext4",
      ["-q", "-F", "-O", "^has_journal", "-E", "lazy_itable_init=1", "-m", "0", scratchImage],
      vmDir,
    )
    createSparseFile(outImage, parseSizeBytes(cfg.vmOutSize || DEFAULT_OUT_SIZE))

    const args = buildQemuArgs({
      kernel: cfg.vmKernel,
      initrd: cfg.vmInitrd,
      cores: job.cores,
      memoryMb: cfg.vmMemoryMb || defaultVmMemoryMb(),
      roImage,
      jobImage,
      storeImage,
      scratchImage,
      outImage,
      offline: job.offline === "1",
    })

    const qemu = await runQemu(cfg.vmQemuBin || "qemu-system-x86_64", args, {
      tmpDir: vmDir,
      timeoutMs: cfg.vmTimeoutMs || DEFAULT_VM_TIMEOUT_MS,
      signal,
    })

    const durationMs = Date.now() - started
    if (qemu.aborted || qemu.timedOut) {
      return {
        status: qemu.timedOut ? "vm timed out" : "vm aborted",
        planBytes: null,
        indexHash: "",
        log: qemu.consoleLog,
        consoleLog: qemu.consoleLog,
        timedOut: qemu.timedOut,
        aborted: qemu.aborted,
        exitCode: qemu.code,
        durationMs,
      }
    }

    extractOutputTar(outImage, outDir, { packDir })

    const statusPath = join(outDir, "status")
    const logPath = join(outDir, "build.log")
    const planPath = join(outDir, "plan.json")
    const indexPath = join(outDir, "index")

    const buildLog = existsSync(logPath) ? readFileSync(logPath, "utf8") : ""
    const status = existsSync(statusPath) ? readFileSync(statusPath, "utf8").trim() : ""
    if (!status) {
      return {
        status: `vm exited ${qemu.code ?? 1} without status`,
        planBytes: null,
        indexHash: "",
        log: [buildLog, qemu.consoleLog].filter(Boolean).join("\n"),
        consoleLog: qemu.consoleLog,
        timedOut: false,
        aborted: false,
        exitCode: qemu.code,
        durationMs,
      }
    }

    return {
      status,
      planBytes: existsSync(planPath) ? readFileSync(planPath) : null,
      indexHash: existsSync(indexPath) ? readFileSync(indexPath, "utf8").trim() : "",
      log: buildLog || qemu.consoleLog,
      consoleLog: qemu.consoleLog,
      timedOut: false,
      aborted: false,
      exitCode: qemu.code,
      durationMs,
    }
  } finally {
    // Always delete disposable VM disks (scratch, out, job, per-job ro).
    rmSync(vmDir, { recursive: true, force: true })
  }
}