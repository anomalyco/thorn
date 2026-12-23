// Build the allowlist and image inputs from a signed Thorn release and a public
// registry commit. Never use a client-supplied name, version, URL or recipe as a job.
// Usage: node catalog.mjs VERSION REVISION [package selections...]
// Without selections it recatalogs the current allowlist.
import { execFileSync } from "node:child_process"
import { createHash, createPublicKey, verify } from "node:crypto"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"

const sha = data => createHash("sha256").update(data).digest("hex")
const releaseKey = "283b72400871191a76edd2680d03ce48df5969ae4259ab4494481694532f9441"
// Compute the tree digest of the CLI's bundled shell runtime from a local probe build.
const shellDigest = home => {
  writeFileSync(`${home}/probe.js`, 'export default thorn.build({ name: "probe", script: "true" })\n')
  const out = execFileSync("image/thorn", ["build", `${home}/probe.js`], {
    env: { HOME: `${process.cwd()}/${home}`, THORN_OFFLINE: "1" },
    encoding: "utf8",
  }).trim()
  const { shell } = JSON.parse(readFileSync(`${out}/../../identity.json`, "utf8"))
  if (!/^[a-f0-9]{64}$/.test(shell ?? "")) throw Error("missing shell runtime digest")
  return shell
}
const packages = "../../../thorn-packages"
const [version, revision, ...given] = process.argv.slice(2)
if (!/^[0-9]+\.[0-9]+\.[0-9]+$/.test(version ?? "") || !/^[0-9a-f]{40}$/.test(revision ?? ""))
  throw Error("usage: node catalog.mjs VERSION REVISION [package selections...]")
const specs = given.length ? given : Object.values(JSON.parse(readFileSync("image/approved.json"))).map(e => e.spec)
const delegated = name => {
  const file = `image/registry/${name}/package.json`
  return existsSync(file) && "delegate" in JSON.parse(readFileSync(file, "utf8"))
}

const url = `https://github.com/anomalyco/thorn/releases/download/v${version}/thorn-linux-x64`
const download = async path => {
  const response = await fetch(path)
  if (!response.ok) throw Error(`${path}: HTTP ${response.status}`)
  return Buffer.from(await response.arrayBuffer())
}
const [cli, sig] = await Promise.all([download(url), download(`${url}.sig`)])
const key = createPublicKey({ key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(releaseKey, "hex")]), format: "der", type: "spki" })
if (!verify(null, Buffer.from(`anomaly.thorn.linux-artifact.v1\n${sha(cli)}\n`), key, sig)) throw Error("invalid Thorn release signature")
writeFileSync("image/thorn", cli, { mode: 0o755 })

execFileSync("git", ["-C", packages, "merge-base", "--is-ancestor", revision, "origin/dev"])
rmSync("image/registry", { recursive: true, force: true })
mkdirSync("image/registry")
execFileSync("sh", ["-c", `git -C "$0" archive "$1" | tar xf - -C image/registry`, packages, revision])
const hints = JSON.parse(readFileSync("image/registry/cache.json"))

const approved = {}
const home = mkdtempSync("./.catalog-")
try {
  const shell = shellDigest(home)
  for (const spec of specs) {
    if (!/^[a-z][a-z0-9-]*(?:@[0-9]+\.[0-9]+\.[0-9]+)?$/.test(spec)) throw Error(spec)
    const [name] = spec.split("@")
    const raw = execFileSync("image/thorn", ["plan", spec, "--json"], {
      env: { HOME: `${process.cwd()}/${home}`, THORN_REGISTRY: `${process.cwd()}/image/registry` },
    })
    const plan = JSON.parse(raw)
    const ids = []
    for (const { action, inputs } of plan.steps) {
      const { source } = action
      if (action.platform !== "linux-amd64" || source.local || source.git || delegated(action.name) ||
          (source.url && !(source.url.startsWith("https://") && /^[a-f0-9]{64}$/.test(source.sha256)))) throw Error(`${spec}: ${action.name} is not a pinned public build`)
      const identity = {
        policy: "thorn:linux-v4", action,
        inputs: inputs.map(({ step, slot }) => {
          const id = ids[step]
          if (!hints[id]) throw Error(`missing input digest: ${id}`)
          return { id, slot, digest: hints[id] }
        }),
        source: "", shell: action.script ? shell : "",
      }
      ids.push(`${sha(JSON.stringify(identity))}-${action.name}`)
    }
    const root = plan.roots[0]
    const action = plan.steps[root].action
    if (action.name !== name || !action.script || action.archives.length) throw Error(name)
    approved[ids[root].slice(0, 64)] = { spec, plan: sha(raw) }
  }
  if (!Object.keys(approved).length) throw Error("select public packages")
  writeFileSync("image/approved.json", JSON.stringify(approved, null, 2) + "\n")
  writeFileSync("image/release.json", JSON.stringify({ version, sha256: sha(cli), registry: revision }, null, 2) + "\n")
} finally {
  execFileSync("chmod", ["-R", "u+w", home])
  rmSync(home, { recursive: true, force: true })
}
