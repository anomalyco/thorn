// Build the allowlist from an exact, reviewed CLI and its embedded registry.
// Never use a client-supplied name, version, URL or recipe as a job.
import { execFileSync } from "node:child_process"
import { createHash } from "node:crypto"
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from "node:fs"

const sha = data => createHash("sha256").update(data).digest("hex")
const cli = "./image/thorn"
if (sha(readFileSync(cli)) !== "ad468f686f642e3070c60fdb17c65c98236ffbfef1fe42f5f0241f7c9985f073") throw Error("expected Thorn v0.3.1 linux-x64")
const shell = "696378745bbb1ea847bf197b58b86cd383b05fdf88425d5365390ed0fa8023cf"
const hints = JSON.parse(readFileSync("../../../thorn-packages/cache.json"))
const approved = {}
const home = mkdtempSync("./.catalog-")
try {
  for (const spec of process.argv.slice(2)) {
    if (!/^[a-z][a-z0-9-]*(?:@[0-9]+\.[0-9]+\.[0-9]+)?$/.test(spec) || spec.includes("blood")) throw Error(spec)
    const [name] = spec.split("@")
    const raw = execFileSync(cli, ["plan", spec], {
      env: { HOME: process.cwd() + "/" + home, THORN_OFFLINE: name === "ripgrep" ? "0" : "1" },
    })
    const plan = JSON.parse(raw)
    const ids = []
    for (const {action, inputs} of plan.steps) {
      if (action.platform !== "linux-amd64" || action.source.local || action.source.git ||
          (action.source.url && !action.source.sha256)) throw Error(name)
      const identity = {
        policy: "thorn:linux-v4", action,
        inputs: inputs.map(({step,slot}) => {
          const id = ids[step]
          if (!hints[id]) throw Error(`missing input digest: ${id}`)
          return {id,slot,digest:hints[id]}
        }),
        source:"", shell: action.script ? shell : "",
      }
      ids.push(`${sha(JSON.stringify(identity))}-${action.name}`)
    }
    const root = plan.roots[0]
    const action = plan.steps[root].action
    if (action.name !== name || !action.script || action.archives.length) throw Error(name)
    approved[ids[root].slice(0,64)] = { spec, plan: sha(raw) }
  }
  if (!Object.keys(approved).length) throw Error("select public packages")
  writeFileSync("image/approved.json", JSON.stringify(approved,null,2)+"\n")
} finally {
  execFileSync("chmod", ["-R","u+w",home])
  rmSync(home,{recursive:true,force:true})
}
