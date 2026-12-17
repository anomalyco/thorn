const hash = /^[a-f0-9]{64}$/
export const approved = (catalog, key) => hash.test(key) && Object.hasOwn(catalog, key)

export const poll = 5 * 60_000
export const idle = 20 * 60_000
export const limit = 6 * 60 * 60_000
export const cooldown = 7 * 24 * 60 * 60_000
export const retry = 60_000
export const queue = 3 * 24 * 60 * 60_000
const restarts = 3

// Keep duplicate misses out even while getAlarm() is null during execution.
// A later miss can restart a job that exhausted Cloudflare's retries; a final
// failure holds the key for a week.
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
// Deterministic for this build key and image: recorded, never retried.
const final = message => Object.assign(Error(message), { final: true })

// The image entrypoint (/job) runs plan and pack once and records the outcome
// under /tmp/job. The Worker never trusts it beyond the checks in collect.
export function launch(container, { spec, plan }) {
  container.start({ enableInternet: true, env: { SPEC: spec, PLAN: plan } })
}

async function run(container, ...args) {
  const process = await container.exec(args, { stderr: "ignore" })
  const result = await process.output()
  if (result.exitCode !== 0) throw Error(`${args.slice(1).join(" ")} exited ${result.exitCode}`)
  return result.stdout
}

async function result(container) {
  const process = await container.exec(["/busybox", "cat", "/tmp/job/result"], { stderr: "ignore" })
  const output = await process.output()
  return output.exitCode === 0 ? text(output.stdout) : null
}

const tail = async container => text(await run(container, "/busybox", "tail", "-c", "2000", "/tmp/job/log")).slice(-2000)

export async function collect(container, { spec, plan }, key) {
  if (await sha(await run(container, "/busybox", "cat", "/tmp/job/plan")) !== plan) throw final("plan mismatch")
  const index = text(await run(container, "/busybox", "cat", "/tmp/job/index"))
  if (!hash.test(index)) throw final("bad pack ID")
  const raw = await run(container, "/busybox", "cat", `/tmp/pack/${index}.json`)
  if (await sha(raw) !== index) throw final("index mismatch")
  const pack = JSON.parse(text(raw))
  const id = `${key}-${spec.split("@")[0]}`
  const record = pack.records.find(r => r.id === id)
  if (pack.version !== 3 || !record || !hash.test(record.blob)) throw final("wrong build")
  const path = `/tmp/pack/${record.blob}.tar.zst`
  const size = Number(text(await run(container, "/busybox", "stat", "-c", "%s", path)))
  if (!Number.isSafeInteger(size) || size < 1 || size > 100000000) throw final(`invalid archive size ${size}`)
  const file = await container.exec(["/busybox", "cat", path], { stderr: "ignore" })
  const { readable, writable } = new FixedLengthStream(size)
  const transfer = Promise.all([file.stdout.pipeTo(writable), file.exitCode]).then(([, code]) => {
    if (code !== 0) throw Error(`cat exited ${code}`)
  })
  return { ...record, body: readable, transfer }
}

// Returns "published", or "exists" when another publisher wrote the key first.
export async function publish(bucket, secret, key, { blob, digest: tree, body, transfer }) {
  if (!hash.test(key) || !hash.test(blob) || !hash.test(tree) || !body) throw Error("invalid build result")
  const signer = await crypto.subtle.importKey("pkcs8", Uint8Array.from(atob(secret), c => c.charCodeAt(0)), "Ed25519", false, ["sign"])
  const message = new TextEncoder().encode(`anomaly.thorn.cache.v1\n${key}\n${blob}${tree}\n`)
  const sig = new Uint8Array(await crypto.subtle.sign("Ed25519", signer, message))
  const meta = blob + tree + hex(sig)
  // R2 validates the stream against sha256 before committing the signature.
  const [, object] = await Promise.all([transfer, bucket.put(`v1/${key}`, body, {
    sha256: blob, onlyIf: { etagDoesNotMatch: "*" }, customMetadata: { meta },
  })])
  return object ? "published" : "exists"
}

// One alarm delivery: start the container, poll it, or publish its result.
// Returns the next alarm time, or null when the job is over. Transient errors,
// including a full container pool, reschedule the same job with jitter:
// Cloudflare's own alarm retries give up after a few quick attempts.
export async function advance({ storage, container, bucket, secret, key, entry, now = Date.now(), random = Math.random }) {
  const job = await storage.get("job") ?? { attempt: 0, queued: now }
  job.queued ??= now
  const status = (state, extra) => bucket.put(`jobs/${key}`, JSON.stringify({ state, at: now, attempt: job.attempt, ...extra }))
  async function finish(state, extra) {
    if (container.running) await container.destroy()
    await storage.delete("job")
    await status(state, extra)
    return null
  }
  async function fail(error, log = "") {
    console.error(JSON.stringify({ key, spec: entry.spec, error, log }))
    await storage.put("until", now + cooldown)
    return finish("failed", { error, log })
  }
  try {
    if (await bucket.head(`v1/${key}`)) return await finish("exists")
    if (container.running && job.started === undefined) await container.destroy()
    if (!container.running) {
      if (job.attempt >= restarts) return await fail("container stopped")
      launch(container, entry)
      await container.setInactivityTimeout(idle)
      job.attempt++
      job.started = now
      await storage.put("job", job)
      await status("building")
      return now + poll
    }
    const outcome = await result(container)
    if (outcome === null) {
      if (now - job.started > limit) return await fail("timed out", await tail(container).catch(() => ""))
      return now + poll
    }
    if (outcome !== "ok") return await fail(outcome, await tail(container))
    const state = await publish(bucket, secret, key, await collect(container, entry, key))
    return await finish(state)
  } catch (error) {
    if (error.final) return fail(error.message)
    if (now - job.queued > queue) return fail(`gave up: ${error.message}`)
    console.error(JSON.stringify({ key, spec: entry.spec, retry: error.message }))
    await storage.put("job", job)
    await status("retrying", { error: error.message.slice(0, 200) }).catch(() => {})
    return now + retry + Math.floor(random() * 4 * retry)
  }
}
