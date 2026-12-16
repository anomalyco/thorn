// Run with the recipe's Bun inside Casket. Read data only: no package code,
// registry credentials, lifecycle hooks or network access during resolution.
const lock = Bun.JSONC.parse(await Bun.file("bun.lock").text())
if (lock.lockfileVersion !== 1 || lock.configVersion !== 1) throw Error("expected Bun lockfile v1")

// Bun 1.4 uses the legacy Wyhash11 of prerelease tags in cache paths.
// Bun.hash uses a different variant.
function tagHash(tag) {
  const data = Buffer.from(tag)
  const p = [0xa0761d6478bd642fn, 0xe7037ed1a0b428dbn, 0x8ebc6af09c88c6e3n, 0x589965cc75374cc3n, 0x1d8e4e27c47d124fn]
  function mix(a, b) {
    const product = a * b
    return BigInt.asUintN(64, product ^ (product >> 64n))
  }
  function word(i, n) {
    if (n <= 0) return p[4]
    if (n === 3) return BigInt(data.readUInt16LE(i) * 256 + data[i + 2])
    if (n <= 4) return BigInt(data.readUIntLE(i, n))
    return BigInt(data.readUInt32LE(i)) << BigInt((n - 4) * 8) | word(i + 4, n - 4)
  }
  let seed = 0n
  for (let i = 0; i < data.length; i += 32) {
    const part = j => word(i + j, Math.min(8, data.length - i - j))
    let next = mix(part(0) ^ seed ^ p[0], part(8) ^ seed ^ p[1])
    if (data.length - i > 16) next ^= mix(part(16) ^ seed ^ p[2], part(24) ^ seed ^ p[3])
    seed = next
  }
  return mix(seed ^ BigInt(data.length), p[4]).toString(16).padStart(16, "0")
}

function matches(rule, target) {
  if (!rule) return true
  const list = [rule].flat()
  return !list.includes("!" + target) && (list.includes(target) || list.every(x => x.startsWith("!")))
}

const visited = new Set()
const packages = new Map()
function visit(path) {
  if (visited.has(path)) return
  visited.add(path)
  const [id, registry, meta, integrity] = lock.packages[path]
  const ws = id.split("@workspace:")[1]
  if (ws !== undefined) return workspace(ws)
  if (registry !== "" || !integrity?.startsWith("sha512-")) throw Error("expected pinned npm package: " + id)
  if (!matches(meta.os, process.platform) || !matches(meta.cpu, process.arch)) return
  const name = id.slice(0, id.lastIndexOf("@"))
  const version = id.slice(name.length + 1)
  const cache = version.replace(/-(.+)$/, (_, tag) => "-" + tagHash(tag))
  packages.set(id, { name, version, cache, digest: Buffer.from(integrity.slice(7), "base64").toString("hex") })
  dependencies(path, meta)
}

function workspace(path) {
  const ws = lock.workspaces[path]
  if (!ws) throw Error("unknown workspace: " + path)
  dependencies(ws.name ?? "", ws, ws.devDependencies)
}

// Nested resolutions are keyed by the chain of package names. Walk up to
// the nearest override before falling back to the top-level entry.
function dependencies(path, meta, dev) {
  for (const name of Object.keys({ ...meta.dependencies, ...meta.optionalDependencies, ...meta.peerDependencies, ...dev })) {
    let parent = path
    while (true) {
      const key = parent ? `${parent}/${name}` : name
      if (Object.hasOwn(lock.packages, key)) {
        visit(key)
        break
      }
      if (!parent) break
      const parts = parent.split("/")
      parts.pop()
      if (parts.at(-1)?.startsWith("@")) parts.pop()
      parent = parts.join("/")
    }
  }
}

for (const root of JSON.parse(process.env.ROOTS)) workspace(root === "." ? "" : root)
await Bun.write(`${process.env.out}/packages.json`, JSON.stringify([...packages.values()]))
