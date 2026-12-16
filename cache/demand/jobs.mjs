const hash = /^[a-f0-9]{64}$/
export const approved = (catalog, key) => hash.test(key) && Object.hasOwn(catalog, key)

// Keep duplicate misses out even while getAlarm() is null during execution.
// A later miss can restart a job that exhausted Cloudflare's retries.
export function schedule(db, key) {
  return db.transaction(async tx => {
    const now = Date.now()
    if (await tx.get("until") > now || await tx.getAlarm()) return false
    await tx.put({ key, until: now + 30 * 60_000 })
    await tx.setAlarm(now)
    return true
  })
}

const hex = data => Array.from(data, b => b.toString(16).padStart(2, "0")).join("")
const sha = async data => hex(new Uint8Array(await crypto.subtle.digest("SHA-256", data)))
const text = data => new TextDecoder().decode(data).trim()

export async function build(container, { spec, plan }, key) {
  const options = { env: { HOME: "/tmp", THORN_HOME: "/tmp/data", THORN_JOBS: "2" }, stderr: "ignore" }
  async function run(...args) {
    const process = await container.exec(args, options)
    const result = await process.output()
    if (result.exitCode !== 0) throw Error(`${args[1]} exited ${result.exitCode}`)
    return result.stdout
  }
  if (await sha(await run("/thorn", "plan", spec)) !== plan) throw Error("plan mismatch")
  const index = text(await run("/thorn", "pack", "/tmp/pack", spec))
  if (!hash.test(index)) throw Error("bad pack ID")
  const raw = await run("/busybox", "cat", `/tmp/pack/${index}.json`)
  if (await sha(raw) !== index) throw Error("index mismatch")
  const pack = JSON.parse(text(raw))
  const id = `${key}-${spec.split("@")[0]}`
  const record = pack.records.find(r => r.id === id)
  if (pack.version !== 3 || !record || !hash.test(record.blob)) throw Error("wrong build")
  const path = `/tmp/pack/${record.blob}.tar.zst`
  const size = Number(text(await run("/busybox", "stat", "-c", "%s", path)))
  if (!Number.isSafeInteger(size) || size < 1 || size > 100000000) throw Error("invalid archive size")
  const file = await container.exec(["/busybox", "cat", path], options)
  const { readable, writable } = new FixedLengthStream(size)
  const transfer = Promise.all([file.stdout.pipeTo(writable), file.exitCode])
  return { ...record, body: readable, transfer }
}

export async function publish(bucket, secret, key, { blob, digest: tree, body, transfer }) {
  if (!hash.test(key) || !hash.test(blob) || !hash.test(tree) || !body) throw Error("invalid build result")
  const signer = await crypto.subtle.importKey("pkcs8", Uint8Array.from(atob(secret), c => c.charCodeAt(0)), "Ed25519", false, ["sign"])
  const message = new TextEncoder().encode(`anomaly.thorn.cache.v1\n${key}\n${blob}${tree}\n`)
  const sig = new Uint8Array(await crypto.subtle.sign("Ed25519", signer, message))
  const meta = blob + tree + hex(sig)
  // R2 validates the stream against sha256 before committing the signature.
  await Promise.all([transfer, bucket.put(`v1/${key}`, body, {
    sha256: blob, onlyIf: { etagDoesNotMatch: "*" }, customMetadata: { meta },
  })])
}
