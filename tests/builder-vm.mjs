import assert from "node:assert/strict"
import { execFileSync, spawnSync } from "node:child_process"
import { createHash } from "node:crypto"
import {
  accessSync,
  chmodSync,
  closeSync,
  constants as fsConstants,
  existsSync,
  ftruncateSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs"
import { join, resolve } from "node:path"
import test from "node:test"
import { loadConfig } from "../cache/builder/builder.mjs"
import {
  buildQemuArgs,
  extractOutputTar,
  parseSizeBytes,
  runVmBuild,
  sanitizedEnv,
  validateJobSpec,
} from "../cache/builder/vm.mjs"
import {
  buildTartRunArgs,
  runDarwinVmBuild,
  tartEnv,
} from "../cache/builder/vm-darwin.mjs"

const sha256 = data => createHash("sha256").update(data).digest("hex")

function makeTarHeader({ name, size = 0, type = "0", prefix = "", corruptChecksum = false }) {
  const buf = Buffer.alloc(512, 0)
  buf.write(name, 0, Math.min(Buffer.byteLength(name), 100), "utf8")
  buf.write("0000644\0", 100, "ascii")
  buf.write("0000000\0", 108, "ascii")
  buf.write("0000000\0", 116, "ascii")
  buf.write(size.toString(8).padStart(11, "0") + "\0", 124, "ascii")
  buf.write("00000000000\0", 136, "ascii")
  buf.fill(0x20, 148, 156)
  buf[156] = type.charCodeAt(0)
  buf.write("ustar\0", 257, "ascii")
  buf.write("00", 263, "ascii")
  if (prefix) buf.write(prefix, 345, Math.min(Buffer.byteLength(prefix), 155), "utf8")
  let sum = 0
  for (let i = 0; i < 512; i++) sum += buf[i]
  if (corruptChecksum) sum += 1
  buf.write(sum.toString(8).padStart(6, "0") + "\0 ", 148, "ascii")
  return buf
}

function makeTar(entries, trailingZeroBlocks = 2) {
  const parts = []
  for (const e of entries) {
    const data = e.data ? Buffer.from(e.data) : Buffer.alloc(0)
    parts.push(makeTarHeader({ ...e, size: e.size ?? data.length }))
    if (data.length > 0) {
      parts.push(data)
      const rem = data.length % 512
      if (rem !== 0) parts.push(Buffer.alloc(512 - rem, 0))
    }
  }
  if (trailingZeroBlocks > 0) parts.push(Buffer.alloc(512 * trailingZeroBlocks, 0))
  return Buffer.concat(parts)
}

function withTmp(t, prefix = "builder-vm-") {
  const base = resolve(".cache")
  mkdirSync(base, { recursive: true })
  const dir = mkdtempSync(join(base, prefix))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  return dir
}

test("loadConfig defaults and validates VM, platforms, drain, and upload settings", () => {
  const base = { COORDINATOR_URL: "https://example.invalid", BUILDER_TOKEN: "secret" }
  const def = loadConfig(base, [])
  assert.equal(def.vm, true)
  assert.deepEqual(def.platforms, ["linux-amd64"])
  assert.equal(def.drain, false)
  assert.equal(def.maxJobs, 10)
  assert.equal(def.uploadPartBytes, 32 * 1024 * 1024)
  assert.equal(def.uploadThresholdBytes, 50 * 1024 * 1024)
  assert.equal(loadConfig({ ...base, THORN_BUILDER_VM: "1" }, []).vm, true)
  assert.equal(loadConfig({ ...base, THORN_BUILDER_VM: "0" }, []).vm, false)
  assert.throws(() => loadConfig({ ...base, THORN_BUILDER_VM: "no" }, []), /invalid THORN_BUILDER_VM/)

  const custom = loadConfig({
    ...base,
    THORN_BUILDER_PLATFORMS: " linux-arm64 , windows-amd64, linux-arm64 ",
    THORN_UPLOAD_PART_BYTES: "65536",
    THORN_UPLOAD_THRESHOLD_BYTES: "65536",
  }, ["--drain", "--max-jobs", "3"])
  assert.deepEqual(custom.platforms, ["linux-arm64", "windows-amd64"])
  assert.equal(custom.drain, true)
  assert.equal(custom.maxJobs, 3)
  assert.equal(custom.uploadPartBytes, 65536)
  assert.equal(custom.uploadThresholdBytes, 65536)
  assert.equal(loadConfig(base, ["--drain", "--max-jobs=7"]).maxJobs, 7)
  assert.throws(() => loadConfig({ ...base, THORN_BUILDER_PLATFORMS: "bad;id" }, []), /invalid THORN_BUILDER_PLATFORMS/)
  assert.throws(() => loadConfig(base, ["--drain", "--max-jobs", "0"]), /invalid --max-jobs/)
  assert.throws(() => loadConfig({ ...base, THORN_UPLOAD_PART_BYTES: String(128 * 1024 * 1024) }, []), /invalid THORN_UPLOAD_PART_BYTES/)
})

test("sanitizedEnv strips BUILDER_TOKEN and all unrelated host env vars", () => {
  const prev = process.env.BUILDER_TOKEN
  process.env.BUILDER_TOKEN = "super-secret-token"
  try {
    const env = sanitizedEnv("/var/lib/thorn-builder/work/job")
    assert.deepEqual(Object.keys(env).sort(), ["PATH", "TMPDIR"])
    assert.equal(env.BUILDER_TOKEN, undefined)
    assert.ok(!JSON.stringify(env).includes("super-secret-token"))
  } finally {
    if (prev === undefined) delete process.env.BUILDER_TOKEN
    else process.env.BUILDER_TOKEN = prev
  }
})

test("validateJobSpec and parseSizeBytes enforce strict inputs", () => {
  const plan = "a".repeat(64)
  assert.deepEqual(
    validateJobSpec({ spec: "make@4.4.1", expectedPlan: plan, cores: "4", cache: "1" }),
    { spec: "make@4.4.1", expectedPlan: plan, cores: "4", cache: "1", offline: "0", platform: "" },
  )
  assert.deepEqual(
    validateJobSpec({ spec: "make@4.4.1", expectedPlan: plan, cores: "4", cache: "1", platform: "android-arm64" }),
    { spec: "make@4.4.1", expectedPlan: plan, cores: "4", cache: "1", offline: "0", platform: "android-arm64" },
  )
  assert.throws(() => validateJobSpec({ spec: "make", expectedPlan: plan, cores: "4", platform: "linux; id" }))
  assert.throws(() => validateJobSpec({ spec: "make", expectedPlan: plan, cores: "4", platform: "../linux-amd64" }))
  assert.throws(() => validateJobSpec({ spec: "make", expectedPlan: plan, cores: "4", platform: "LINUX-amd64" }))
  assert.throws(() => validateJobSpec({ spec: "make; id", expectedPlan: plan, cores: "4" }))
  assert.throws(() => validateJobSpec({ spec: "../make", expectedPlan: plan, cores: "4" }))
  assert.throws(() => validateJobSpec({ spec: "make", expectedPlan: "deadbeef", cores: "4" }))
  assert.throws(() => validateJobSpec({ spec: "make", expectedPlan: plan, cores: "0" }))
  assert.equal(parseSizeBytes("64G"), 64 * 1024 ** 3)
  assert.equal(parseSizeBytes("4M"), 4 * 1024 ** 2)
  assert.throws(() => parseSizeBytes("10T"))
})

test("buildQemuArgs enforces KVM, readonly inputs, no-reboot, and offline isolation", () => {
  const common = {
    kernel: "/vm/vmlinuz",
    initrd: "/vm/initrd.img",
    cores: "4",
    memoryMb: 4096,
    roImage: "/j/ro.img",
    jobImage: "/j/job.img",
    scratchImage: "/j/scratch.img",
    outImage: "/j/out.img",
  }
  const online = buildQemuArgs({ ...common, storeImage: "/vm/store.img", offline: false })
  assert.ok(online.includes("-enable-kvm"))
  assert.ok(online.includes("-no-reboot"))
  assert.ok(online.includes("-nodefaults"))
  assert.ok(online.includes("file=/j/ro.img,if=none,id=ro,format=raw,readonly=on"))
  assert.ok(online.includes("file=/j/job.img,if=none,id=job,format=raw,readonly=on"))
  assert.ok(online.includes("file=/vm/store.img,if=none,id=store,format=raw,readonly=on"))
  assert.ok(online.includes("user,id=net0,ipv6=off"))

  const offline = buildQemuArgs({ ...common, storeImage: "", offline: true })
  assert.ok(!offline.some(a => a.includes("id=store")))
  assert.ok(!offline.includes("-netdev"))
})

test("extractOutputTar extracts allowlisted files and stops at sparse zero block", t => {
  const dir = withTmp(t)
  const img = join(dir, "out.img")
  const dest = join(dir, "dest")
  const packDir = join(dir, "pack")
  const h = "b".repeat(64)
  const blob = "c".repeat(64)
  const tar = makeTar([
    { name: "./", type: "5" },
    { name: "./pack/", type: "5" },
    { name: `./pack/${h}.json`, data: '{"version":3}' },
    { name: `./pack/${blob}.tar.zst`, data: "zstd-bytes" },
    { name: "plan.json", data: '{"steps":[]}' },
    { name: "index", data: `${h}\n` },
    { name: "build.log", data: "ok log\n" },
    { name: "status", data: "ok\n" },
  ])
  writeFileSync(img, tar)
  // Extend to a 1 GiB sparse file to verify we stop at the first zero block.
  const fd = openSync(img, fsConstants.O_WRONLY)
  ftruncateSync(fd, 1024 * 1024 * 1024)
  closeSync(fd)

  const got = extractOutputTar(img, dest, { packDir })
  assert.equal(got.length, 6)
  assert.equal(readFileSync(join(dest, "status"), "utf8"), "ok\n")
  assert.equal(readFileSync(join(dest, "plan.json"), "utf8"), '{"steps":[]}')
  assert.equal(readFileSync(join(packDir, `${blob}.tar.zst`), "utf8"), "zstd-bytes")
  assert.equal(statSync(join(packDir, `${blob}.tar.zst`)).mode & 0o777, 0o600)
})

test("extractOutputTar rejects traversal, symlinks, devices, unknown files, bad checksum, duplicates, and truncation", t => {
  const dir = withTmp(t)
  const cases = [
    ["traversal", [{ name: "../evil", data: "x" }], /traversal|disallowed/],
    ["nested traversal", [{ name: "pack/../../evil", data: "x" }], /traversal|disallowed/],
    ["absolute", [{ name: "/etc/passwd", data: "x" }], /disallowed/],
    ["unknown file", [{ name: "evil", data: "x" }], /disallowed/],
    ["unknown pack file", [{ name: "pack/not-a-hash.tar.zst", data: "x" }], /disallowed/],
    ["unknown dir", [{ name: "etc/", type: "5" }], /disallowed/],
    ["symlink", [{ name: "status", type: "2" }], /disallowed tar entry type/],
    ["hardlink", [{ name: "status", type: "1" }], /disallowed tar entry type/],
    ["char dev", [{ name: "status", type: "3" }], /disallowed tar entry type/],
    ["fifo", [{ name: "status", type: "6" }], /disallowed tar entry type/],
    ["pax header", [{ name: "PaxHeader/status", type: "x", data: "10 path=a\n" }], /disallowed tar entry type/],
    ["prefix", [{ name: "status", prefix: "pack", data: "ok" }], /prefix/],
    ["bad checksum", [{ name: "status", data: "ok", corruptChecksum: true }], /checksum/],
    ["duplicate", [{ name: "status", data: "ok" }, { name: "status", data: "ok" }], /duplicate/],
    ["oversized", [{ name: "index", data: "x".repeat(300) }], /exceeds limit/],
  ]
  for (const [label, entries, pattern] of cases) {
    const img = join(dir, `${label.replace(/\s+/g, "-")}.img`)
    const dest = join(dir, `dest-${label.replace(/\s+/g, "-")}`)
    writeFileSync(img, makeTar(entries))
    assert.throws(() => extractOutputTar(img, dest), pattern, label)
  }

  // Truncated entry (header claims 4096 bytes, file ends right after header).
  const truncImg = join(dir, "trunc.img")
  writeFileSync(truncImg, makeTarHeader({ name: "status", size: 4096 }))
  assert.throws(() => extractOutputTar(truncImg, join(dir, "dest-trunc")), /truncated/)
})

function kvmAvailable() {
  try {
    accessSync("/dev/kvm", fsConstants.R_OK | fsConstants.W_OK)
  } catch {
    return "no rw access to /dev/kvm"
  }
  const env = sanitizedEnv()
  if (spawnSync("qemu-system-x86_64", ["--version"], { env, stdio: "ignore" }).status !== 0) {
    return "qemu-system-x86_64 not installed"
  }
  if (spawnSync("mkfs.ext4", ["-V"], { env, stdio: "ignore" }).status !== 0) {
    return "mkfs.ext4 not installed"
  }
  const kernel = process.env.THORN_VM_KERNEL || "/var/lib/thorn-builder/vm/vmlinuz"
  const initrd = process.env.THORN_VM_INITRD || "/var/lib/thorn-builder/vm/initrd.img"
  if (!existsSync(kernel) || !existsSync(initrd)) {
    return `missing THORN_VM_KERNEL/THORN_VM_INITRD (${kernel}, ${initrd})`
  }
  return null
}

test("KVM integration: real thorn build, no BUILDER_TOKEN leak, and read-only overlayfs store", async t => {
  const skipReason = kvmAvailable()
  if (skipReason) return t.skip(skipReason)

  const thornBin = process.env.THORN_BIN || resolve("bin/thorn")
  if (!existsSync(thornBin)) return t.skip(`missing thorn binary: ${thornBin}`)

  const kernel = process.env.THORN_VM_KERNEL || "/var/lib/thorn-builder/vm/vmlinuz"
  const initrd = process.env.THORN_VM_INITRD || "/var/lib/thorn-builder/vm/initrd.img"
  const dir = withTmp(t, "builder-kvm-live-")
  const registry = join(dir, "registry")
  const probeHome = join(dir, "probe-home")
  mkdirSync(join(registry, "tiny"), { recursive: true })
  mkdirSync(probeHome, { recursive: true })

  writeFileSync(join(registry, "tiny", "package.json"), JSON.stringify({ name: "tiny", version: "1.0.0", build: "source" }) + "\n")
  writeFileSync(join(registry, "tiny", "default.js"), [
    "export default thorn.build({",
    '  name: "tiny",',
    '  script: "mkdir -p $out/bin && printf \'#!/bin/sh\\\\necho kvm-ok\\\\n\' > $out/bin/tiny && chmod +x $out/bin/tiny",',
    "})",
    "",
  ].join("\n"))

  const planRaw = execFileSync(thornBin, ["plan", "tiny", "--json"], {
    env: { ...sanitizedEnv(), HOME: probeHome, THORN_HOME: probeHome, THORN_REGISTRY: registry, THORN_OFFLINE: "1", THORN_CACHE: "0" },
  })
  const expectedPlan = sha256(planRaw)

  // Seed a read-only warm store image.
  const storeStage = join(dir, "store-stage")
  const storeImg = join(dir, "store.img")
  mkdirSync(join(storeStage, "sources"), { recursive: true })
  writeFileSync(join(storeStage, "sources", "seed-marker"), "initial-seed\n")
  execFileSync("mkfs.ext4", ["-q", "-F", "-O", "^has_journal", "-E", "root_owner=0:0", "-m", "0", "-d", storeStage, storeImg, "16M"], {
    env: sanitizedEnv(dir),
  })
  const storeHashBefore = sha256(readFileSync(storeImg))

  const secret = "canary-builder-token-9f8e7d6c5b4a"
  const prevToken = process.env.BUILDER_TOKEN
  process.env.BUILDER_TOKEN = secret
  try {
    // 1. Real thorn plan + pack inside an ephemeral KVM VM with overlayfs store.
    const job1 = join(dir, "job1")
    const pack1 = join(job1, "pack")
    const res1 = await runVmBuild({
      thornBin,
      registry,
      cores: "2",
      thornCache: "0",
      thornOffline: "1",
      vmKernel: kernel,
      vmInitrd: initrd,
      vmStoreImage: storeImg,
      vmMemoryMb: 2048,
      vmScratchSize: "2G",
      vmOutSize: "256M",
      vmTimeoutMs: 120_000,
    }, { spec: "tiny", expectedPlan, jobDir: job1, packDir: pack1 })

    assert.equal(res1.status, "ok", `vm failed: ${res1.status}\n${res1.log}\n${res1.consoleLog}`)
    assert.equal(sha256(res1.planBytes), expectedPlan)
    assert.match(res1.indexHash, /^[a-f0-9]{64}$/)
    const pack = JSON.parse(readFileSync(join(pack1, `${res1.indexHash}.json`), "utf8"))
    assert.equal(pack.version, 3)
    assert.ok(pack.records.some(r => r.id.endsWith("-tiny") && existsSync(join(pack1, `${r.blob}.tar.zst`))))
    assert.equal(sha256(readFileSync(storeImg)), storeHashBefore, "store.img must remain unmodified")
    assert.ok(!existsSync(join(job1, "vm")), "disposable VM disks must be deleted")

    // 2. Probe binary: verify no BUILDER_TOKEN leak and verify writes to /mnt/home do not persist.
    const probeBin = join(dir, "probe-thorn")
    writeFileSync(probeBin, [
      "#!/bin/sh",
      'if [ "$1" = "plan" ]; then',
      '  echo "UID=$(id -u)" >&2',
      '  echo "SEED=$(cat /mnt/home/sources/seed-marker 2>/dev/null || echo MISSING)" >&2',
      '  echo "POISON_BEFORE=$(cat /mnt/home/poison 2>/dev/null || echo ABSENT)" >&2',
      '  echo "poisoned" > /mnt/home/poison',
      '  echo "mutated" > /mnt/home/sources/seed-marker 2>/dev/null || true',
      '  if env | grep -q "canary-builder-token"; then echo "LEAK=env" >&2; fi',
      '  if grep -q "canary-builder-token" /proc/cmdline; then echo "LEAK=cmdline" >&2; fi',
      '  if grep -rq "canary-builder-token" /mnt/job 2>/dev/null; then echo "LEAK=job" >&2; fi',
      '  printf "{}"',
      "  exit 0",
      "fi",
      "exit 42",
      "",
    ].join("\n"))
    chmodSync(probeBin, 0o755)
    const emptyPlanHash = sha256(Buffer.from("{}"))

    const runProbe = name => runVmBuild({
      thornBin: probeBin,
      registry,
      cores: "1",
      thornCache: "0",
      thornOffline: "1",
      vmKernel: kernel,
      vmInitrd: initrd,
      vmStoreImage: storeImg,
      vmMemoryMb: 1024,
      vmScratchSize: "512M",
      vmOutSize: "64M",
      vmTimeoutMs: 60_000,
    }, { spec: "tiny", expectedPlan: emptyPlanHash, jobDir: join(dir, name), packDir: join(dir, name, "pack") })

    const p1 = await runProbe("probe1")
    const p2 = await runProbe("probe2")
    assert.equal(p1.status, "pack exited 42", p1.log)
    assert.match(p1.log, /SEED=initial-seed/)
    assert.match(p1.log, /POISON_BEFORE=ABSENT/)
    assert.ok(!p1.log.includes("LEAK="), `secret leaked: ${p1.log}`)
    assert.ok(!p1.log.includes(secret))

    assert.equal(p2.status, "pack exited 42", p2.log)
    assert.match(p2.log, /SEED=initial-seed/)
    assert.match(p2.log, /POISON_BEFORE=ABSENT/, "VM #1 write leaked into VM #2")
    assert.equal(sha256(readFileSync(storeImg)), storeHashBefore, "store.img must remain unmodified after probe")
  } finally {
    if (prevToken === undefined) delete process.env.BUILDER_TOKEN
    else process.env.BUILDER_TOKEN = prevToken
    execFileSync("chmod", ["-R", "u+w", probeHome], { stdio: "ignore" })
  }
})

test("tartEnv strips secrets and buildTartRunArgs mounts inputs read-only", () => {
  const base = { COORDINATOR_URL: "https://example.invalid", BUILDER_TOKEN: "secret" }
  assert.equal(loadConfig({ ...base, THORN_VM_BACKEND: "tart" }, []).vmBackend, "tart")
  assert.equal(loadConfig({ ...base, THORN_VM_BACKEND: "qemu" }, []).vmBackend, "qemu")
  assert.throws(() => loadConfig({ ...base, THORN_VM_BACKEND: "vbox" }, []), /invalid THORN_VM_BACKEND/)

  const prev = process.env.BUILDER_TOKEN
  process.env.BUILDER_TOKEN = "canary-secret"
  try {
    const env = tartEnv({ tartHome: "/var/lib/thorn-builder/tart", tmpDir: "/tmp/x" })
    assert.equal(env.BUILDER_TOKEN, undefined)
    assert.equal(env.TART_HOME, "/var/lib/thorn-builder/tart")
    assert.equal(env.HOME, "/var/lib/thorn-builder/tart")
    assert.equal(env.TMPDIR, "/tmp/x")
  } finally {
    if (prev === undefined) delete process.env.BUILDER_TOKEN
    else process.env.BUILDER_TOKEN = prev
  }

  const args = buildTartRunArgs({
    vmName: "thorn-job-1234",
    roDir: "/j/ro",
    jobDir: "/j/job",
    outShareDir: "/j/out",
    storeDir: "/s",
    softnet: true,
  })
  assert.ok(args.includes("--no-graphics"))
  assert.ok(args.includes("--dir=ro:/j/ro:ro"))
  assert.ok(args.includes("--dir=job:/j/job:ro"))
  assert.ok(args.includes("--dir=store:/s:ro"))
  assert.ok(args.includes("--dir=out:/j/out"))
  assert.ok(args.includes("--net-softnet"))
  assert.equal(args.at(-1), "thorn-job-1234")
})

test("extractOutputTar rejects symlinked archive path", t => {
  const dir = withTmp(t, "builder-vm-sym-")
  const real = join(dir, "real.tar")
  const link = join(dir, "link.tar")
  writeFileSync(real, makeTar([{ name: "status", data: "ok\n" }]))
  symlinkSync(real, link)
  assert.throws(() => extractOutputTar(link, join(dir, "out")), /ELOOP|not a regular file/)
})

test("runDarwinVmBuild extracts ustar output, strips BUILDER_TOKEN, rejects symlink out.tar, and deletes VM", async t => {
  const dir = withTmp(t, "builder-tart-")
  const thornBin = join(dir, "thorn")
  const registry = join(dir, "registry")
  const tartHome = join(dir, "tart-home")
  const callsFile = join(dir, "calls.log")
  const fakeTar = join(dir, "fixture.tar")
  const fakeTart = join(dir, "fake-tart")
  writeFileSync(thornBin, "#!/bin/sh\n", { mode: 0o755 })
  mkdirSync(registry)
  mkdirSync(tartHome)
  writeFileSync(join(registry, "README"), "r")

  const plan = Buffer.from('{"steps":[]}')
  const planHash = sha256(plan)
  const idxHash = "a".repeat(64)
  const blobHash = "b".repeat(64)
  writeFileSync(fakeTar, makeTar([
    { name: "status", data: "ok\n" },
    { name: "plan.json", data: plan },
    { name: "index", data: `${idxHash}\n` },
    { name: "build.log", data: "built\n" },
    { name: "pack", type: "5" },
    { name: `pack/${idxHash}.json`, data: "{}" },
    { name: `pack/${blobHash}.tar.zst`, data: "zstd" },
  ]))

  writeFileSync(fakeTart, [
    "#!/bin/sh",
    "set -eu",
    `printf '%s\\n' "$*" >> "${callsFile}"`,
    `if env | grep -q 'canary-tart-token'; then echo 'LEAK' >> "${callsFile}"; exit 9; fi`,
    'if [ "$1" = "run" ]; then',
    '  out=""',
    '  for a in "$@"; do case "$a" in --dir=out:*) out="${a#--dir=out:}" ;; esac; done',
    `  if [ -f "${dir}/make-symlink" ]; then ln -s "${fakeTar}" "$out/out.tar"; else cp "${fakeTar}" "$out/out.tar"; fi`,
    "fi",
    "",
  ].join("\n"), { mode: 0o755 })

  const prev = process.env.BUILDER_TOKEN
  process.env.BUILDER_TOKEN = "canary-tart-token"
  try {
    const cfg = {
      thornBin,
      registry,
      cores: "4",
      thornCache: "1",
      vmTartBin: fakeTart,
      vmTartHome: tartHome,
      vmTartBase: "thorn-macos-base",
      vmMemoryMb: 8192,
      vmTimeoutMs: 30_000,
    }
    const job1 = join(dir, "job1")
    const pack1 = join(job1, "pack")
    const res = await runDarwinVmBuild(cfg, {
      spec: "argon2",
      expectedPlan: planHash,
      platform: "darwin-arm64",
      jobDir: job1,
      packDir: pack1,
    })
    assert.equal(res.status, "ok")
    assert.equal(res.indexHash, idxHash)
    assert.equal(sha256(res.planBytes), planHash)
    assert.equal(readFileSync(join(pack1, `${blobHash}.tar.zst`), "utf8"), "zstd")
    assert.ok(!existsSync(join(job1, "vm")), "per-job vm dir must be cleaned up")

    const calls1 = readFileSync(callsFile, "utf8")
    assert.ok(!calls1.includes("LEAK"))
    assert.match(calls1, /^clone thorn-macos-base thorn-job-/m)
    assert.match(calls1, /^set thorn-job-\S+ --cpu 4 --memory 8192$/m)
    assert.match(calls1, /^delete thorn-job-/m)

    // Symlink out.tar must be rejected and VM still deleted.
    writeFileSync(join(dir, "make-symlink"), "1")
    writeFileSync(callsFile, "")
    const job2 = join(dir, "job2")
    await assert.rejects(
      () => runDarwinVmBuild(cfg, {
        spec: "argon2",
        expectedPlan: planHash,
        platform: "darwin-arm64",
        jobDir: job2,
        packDir: join(job2, "pack"),
      }),
      /not a regular file/,
    )
    assert.match(readFileSync(callsFile, "utf8"), /^delete thorn-job-/m)
    assert.ok(!existsSync(join(job2, "vm")))
  } finally {
    if (prev === undefined) delete process.env.BUILDER_TOKEN
    else process.env.BUILDER_TOKEN = prev
  }
})