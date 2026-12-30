// Build the allowlist and image inputs from a signed Thorn release and a public
// registry commit. Never use a client-supplied name, version, URL or recipe as a job.
// Usage: node catalog.mjs [--platform <target>] [--merge] [--thorn <path>] VERSION REVISION [package selections...]
// Without selections it recatalogs the current allowlist (or the target platform's entries with --merge).
import { execFileSync } from "node:child_process"
import { createHash, createPublicKey, verify } from "node:crypto"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"

const sha = data => createHash("sha256").update(data).digest("hex")
const releaseKey = "283b72400871191a76edd2680d03ce48df5969ae4259ab4494481694532f9441"
const ALLOWED_PLATFORMS = new Set(["linux-amd64", "linux-arm64", "android-arm64", "windows-amd64", "darwin-arm64", "darwin-amd64", "ios-arm64", "ios-sim-arm64"])
const DEFAULT_PLATFORM = "linux-amd64"

const RELEASE_ASSETS = {
  "linux-amd64": { asset: "thorn-linux-x64", sigOs: "linux" },
  "linux-arm64": { asset: "thorn-linux-arm64", sigOs: "linux" },
  "darwin-arm64": { asset: "thorn-macos-arm64", sigOs: "macos" },
  "windows-amd64": { asset: "thorn-windows-x64.exe", sigOs: "windows" },
}

function detectHostPlatform() {
  if (process.platform === "linux" && process.arch === "x64") return "linux-amd64"
  if (process.platform === "linux" && process.arch === "arm64") return "linux-arm64"
  if (process.platform === "darwin" && process.arch === "arm64") return "darwin-arm64"
  if (process.platform === "win32" && process.arch === "x64") return "windows-amd64"
  throw Error(`unsupported host platform: ${process.platform}-${process.arch}`)
}

function policyFor(runsOn) {
  if (runsOn.startsWith("linux-")) return "thorn:linux-v5"
  if (runsOn.startsWith("windows-")) return "thorn:windows-v5"
  if (runsOn.startsWith("darwin-")) return "thorn:darwin-v5"
  throw Error(`unsupported runsOn platform: ${runsOn}`)
}

function parseArgs(argv) {
  let targetPlatform = DEFAULT_PLATFORM
  let merge = false
  let thornPath = ""
  const positional = []
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]
    if (arg === "--merge") {
      merge = true
    } else if (arg === "--platform") {
      targetPlatform = argv[++i] ?? ""
    } else if (arg.startsWith("--platform=")) {
      targetPlatform = arg.slice("--platform=".length)
    } else if (arg === "--thorn") {
      thornPath = argv[++i] ?? ""
    } else if (arg.startsWith("--thorn=")) {
      thornPath = arg.slice("--thorn=".length)
    } else if (arg.startsWith("-")) {
      throw Error(`unknown option: ${arg}`)
    } else {
      positional.push(arg)
    }
  }
  if (!ALLOWED_PLATFORMS.has(targetPlatform)) {
    throw Error(`unsupported --platform: ${targetPlatform}`)
  }
  const [version, revision, ...given] = positional
  if (!/^[0-9]+\.[0-9]+\.[0-9]+$/.test(version ?? "") || !/^[0-9a-f]{40}$/.test(revision ?? "")) {
    throw Error("usage: node catalog.mjs [--platform <target>] [--merge] [--thorn <path>] VERSION REVISION [package selections...]")
  }
  return { targetPlatform, merge, thornPath, version, revision, given }
}

function thornEnv(homeAbs, extra = {}) {
  const env = {
    HOME: homeAbs,
    THORN_HOME: homeAbs,
    ...extra,
  }
  if (process.platform === "win32") {
    for (const k of ["PATH", "SystemRoot", "WINDIR", "COMSPEC", "PATHEXT", "TEMP", "TMP", "LOCALAPPDATA", "APPDATA"]) {
      if (process.env[k] !== undefined) env[k] = process.env[k]
    }
    env.USERPROFILE = homeAbs
  }
  return env
}

// Compute the CLI's bundled shell runtime digest (and macOS CLT/SDK toolchain
// identity, when present) from a local probe build.
const probeRuntime = (cliPath, homeAbs, stepPlatform = "", stepRunsOn = "") => {
  const crossDarwin = stepRunsOn.startsWith("darwin-") && stepPlatform && stepPlatform !== stepRunsOn
  const probe = join(homeAbs, crossDarwin ? `probe-${stepPlatform}.js` : "probe.js")
  const body = crossDarwin
    ? `export default thorn.build({ name: "probe", runsOn: ${JSON.stringify(stepRunsOn)}, script: "true" })\n`
    : 'export default thorn.build({ name: "probe", script: "true" })\n'
  writeFileSync(probe, body)
  const args = ["build", probe, ...(crossDarwin ? ["--platform", stepPlatform] : [])]
  const out = execFileSync(cliPath, args, {
    env: thornEnv(homeAbs, { THORN_OFFLINE: "1" }),
    encoding: "utf8",
  }).trim()
  const { shell, toolchain = "" } = JSON.parse(readFileSync(join(out, "..", "..", "identity.json"), "utf8"))
  if (!/^[a-f0-9]{64}$/.test(shell ?? "")) throw Error("missing shell runtime digest")
  return { shell, toolchain: typeof toolchain === "string" ? toolchain : "" }
}

const packages = "../../../thorn-packages"
const { targetPlatform, merge, thornPath, version, revision, given } = parseArgs(process.argv.slice(2))
const hostPlatform = detectHostPlatform()

const existingApproved = existsSync("image/approved.json")
  ? JSON.parse(readFileSync("image/approved.json", "utf8"))
  : {}
const existingRelease = existsSync("image/release.json")
  ? JSON.parse(readFileSync("image/release.json", "utf8"))
  : null

let specs
if (given.length) {
  specs = [...new Set(given)]
} else if (merge) {
  const forTarget = Object.values(existingApproved)
    .filter(e => (e.platform ?? DEFAULT_PLATFORM) === targetPlatform)
    .map(e => e.spec)
  specs = [...new Set(forTarget.length ? forTarget : Object.values(existingApproved).map(e => e.spec))]
} else {
  specs = [...new Set(Object.values(existingApproved).map(e => e.spec))]
}

const delegated = name => {
  const file = join("image", "registry", name, "package.json")
  return existsSync(file) && "delegate" in JSON.parse(readFileSync(file, "utf8"))
}

mkdirSync("image", { recursive: true })
let cliPath
let cliSha
if (thornPath) {
  cliPath = resolve(thornPath)
  cliSha = sha(readFileSync(cliPath))
} else {
  const { asset, sigOs } = RELEASE_ASSETS[hostPlatform]
  const url = `https://github.com/anomalyco/thorn/releases/download/v${version}/${asset}`
  const download = async path => {
    const response = await fetch(path)
    if (!response.ok) throw Error(`${path}: HTTP ${response.status}`)
    return Buffer.from(await response.arrayBuffer())
  }
  const [cli, sig] = await Promise.all([download(url), download(`${url}.v2.sig`)])
  cliSha = sha(cli)
  const key = createPublicKey({
    key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(releaseKey, "hex")]),
    format: "der",
    type: "spki",
  })
  if (!verify(null, Buffer.from(`anomaly.thorn.stable.${sigOs}-artifact.v2\n${version}\n${cliSha}\n`), key, sig)) {
    throw Error("invalid Thorn release signature")
  }
  cliPath = resolve(join("image", process.platform === "win32" ? "thorn.exe" : "thorn"))
  writeFileSync(cliPath, cli, { mode: 0o755 })
}

execFileSync("git", ["-C", packages, "merge-base", "--is-ancestor", revision, "origin/dev"])
const registryDir = resolve(join("image", "registry"))
rmSync(registryDir, { recursive: true, force: true })
mkdirSync(registryDir, { recursive: true })
const archiveTar = resolve(join("image", ".registry.tar"))
try {
  execFileSync("git", ["-C", packages, "archive", "--format=tar", `--output=${archiveTar}`, revision])
  execFileSync("tar", ["-xf", archiveTar, "-C", registryDir])
} finally {
  rmSync(archiveTar, { force: true })
}

const approved = {}
if (merge) {
  const givenSet = new Set(given)
  for (const [k, entry] of Object.entries(existingApproved)) {
    const entryPlat = entry.platform ?? DEFAULT_PLATFORM
    if (entryPlat !== targetPlatform || (given.length > 0 && !givenSet.has(entry.spec))) {
      approved[k] = entry
    }
  }
}

const home = mkdtempSync("./.catalog-")
const homeAbs = resolve(home)
try {
  const runtimeCache = new Map()
  const getRuntime = (stepPlatform, stepRunsOn) => {
    const key = stepRunsOn.startsWith("darwin-") ? `${stepRunsOn}:${stepPlatform}` : stepRunsOn
    if (!runtimeCache.has(key)) runtimeCache.set(key, probeRuntime(cliPath, homeAbs, stepPlatform, stepRunsOn))
    return runtimeCache.get(key)
  }
  for (const spec of specs) {
    if (!/^[a-z][a-z0-9-]*(?:@[0-9]+\.[0-9]+\.[0-9]+)?$/.test(spec)) throw Error(spec)
    const [name] = spec.split("@")
    const planArgs = ["plan", spec, "--json"]
    if (targetPlatform) planArgs.push("--platform", targetPlatform)
    const raw = execFileSync(cliPath, planArgs, {
      env: thornEnv(homeAbs, { THORN_REGISTRY: registryDir }),
    })
    const plan = JSON.parse(raw)
    const ids = []
    for (const { action, inputs } of plan.steps) {
      const { source } = action
      const stepPlatform = action.platform
      const stepRunsOn = action.runsOn || action.platform
      if (!ALLOWED_PLATFORMS.has(stepPlatform) || !ALLOWED_PLATFORMS.has(stepRunsOn) ||
          source.local || source.git || delegated(action.name) ||
          (source.url && !(source.url.startsWith("https://") && /^[a-f0-9]{64}$/.test(source.sha256)))) {
        throw Error(`${spec}: ${action.name} is not a pinned public build`)
      }
      const rt = action.script ? getRuntime(stepPlatform, stepRunsOn) : null
      const identity = {
        policy: policyFor(stepRunsOn),
        action,
        inputs: inputs.map(({ step, slot }) => ({ id: ids[step], slot })),
        source: "",
        shell: rt ? rt.shell : "",
        ...(rt?.toolchain ? { toolchain: rt.toolchain } : {}),
      }
      ids.push(`${sha(JSON.stringify(identity))}-${action.name}`)
    }
    const root = plan.roots[0]
    const action = plan.steps[root].action
    // Recipe `run` steps serialize as `action.argv` in Thorn's plan JSON (windows-amd64).
    const hasRun = (Array.isArray(action.argv) && action.argv.length > 0) ||
      (Array.isArray(action.run) ? action.run.length > 0 : Boolean(action.run))
    if (action.name !== name || (!action.script && !hasRun) || action.archives.length) throw Error(name)
    const rootPlatform = action.platform || targetPlatform
    const rootRunsOn = action.runsOn || rootPlatform
    approved[ids[root].slice(0, 64)] = {
      spec,
      ...((plan.steps[root].version || action.version) ? { version: plan.steps[root].version || action.version } : {}),
      plan: sha(raw),
      platform: rootPlatform,
      runsOn: rootRunsOn,
    }
  }
  if (!Object.keys(approved).length) throw Error("select public packages")
  writeFileSync("image/approved.json", JSON.stringify(approved, null, 2) + "\n")

  const sameVersion = merge && existingRelease?.version === version
  const binaries = {
    ...(sameVersion && existingRelease.binaries ? existingRelease.binaries : {}),
    ...(sameVersion && existingRelease.sha256 && !existingRelease.binaries?.["linux-amd64"]
      ? { "linux-amd64": existingRelease.sha256 }
      : {}),
    [hostPlatform]: cliSha,
  }
  const releaseOut = {
    version,
    sha256: binaries["linux-amd64"] ?? cliSha,
    registry: revision,
    ...(Object.keys(binaries).length > 1 || hostPlatform !== "linux-amd64" ? { binaries } : {}),
  }
  writeFileSync("image/release.json", JSON.stringify(releaseOut, null, 2) + "\n")
} finally {
  if (process.platform !== "win32") {
    execFileSync("chmod", ["-R", "u+w", home])
  }
  rmSync(home, { recursive: true, force: true, maxRetries: 3, retryDelay: 100 })
}
