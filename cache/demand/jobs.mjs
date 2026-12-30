const hash = /^[a-f0-9]{64}$/
export const PLATFORM_RE = /^[a-z][a-z0-9]*(?:-[a-z0-9]+)+$/
export const DEFAULT_PLATFORM = "linux-amd64"
export const approved = (catalog, key) => hash.test(key) && Object.hasOwn(catalog, key)
export const entryPlatform = entry => entry?.platform ?? DEFAULT_PLATFORM
export const entryRunsOn = entry => entry?.runsOn ?? entry?.platform ?? DEFAULT_PLATFORM

export const leaseTtl = 10 * 60_000
export const limit = 6 * 60 * 60_000
export const cooldown = 7 * 24 * 60 * 60_000
export const maxAttempts = 3
export const maxArchiveSize = 1_073_741_824 // 1 GiB
export const maxSingleSubmitSize = 50 * 1024 * 1024 // 50 MiB (under Cloudflare Pro's 100 MB body cap)
export const maxPartSize = 64 * 1024 * 1024 // 64 MiB per multipart upload request
export const maxPartCount = 10_000 // R2 multipart upload limit
export const maxHeaderSize = 8 * 1024 * 1024
export const SUBMIT_CONTENT_TYPE = "application/vnd.thorn.submit-v1"

const encoder = new TextEncoder()
const decoder = new TextDecoder()

const hex = data => Array.from(data, b => b.toString(16).padStart(2, "0")).join("")
const sha = async data => hex(new Uint8Array(await crypto.subtle.digest("SHA-256", typeof data === "string" ? encoder.encode(data) : data)))
const final = message => Object.assign(Error(message), { final: true })

// Pure-JS incremental SHA-256 (FIPS 180-4) so archive digests are verified
// while streaming in O(1) memory across both Cloudflare Workers and Node.js.
const K = new Uint32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
])

export function createSha256() {
  const h = new Uint32Array([
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ])
  const buf = new Uint8Array(64)
  const w = new Uint32Array(64)
  let bufLen = 0
  let totalBytes = 0

  function compress(block, offset) {
    for (let i = 0; i < 16; i++) {
      const j = offset + i * 4
      w[i] = ((block[j] << 24) | (block[j + 1] << 16) | (block[j + 2] << 8) | block[j + 3]) >>> 0
    }
    for (let i = 16; i < 64; i++) {
      const s0 = ((w[i - 15] >>> 7) | (w[i - 15] << 25)) ^ ((w[i - 15] >>> 18) | (w[i - 15] << 14)) ^ (w[i - 15] >>> 3)
      const s1 = ((w[i - 2] >>> 17) | (w[i - 2] << 15)) ^ ((w[i - 2] >>> 19) | (w[i - 2] << 13)) ^ (w[i - 2] >>> 10)
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0
    }
    let a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
    for (let i = 0; i < 64; i++) {
      const S1 = ((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7))
      const ch = (e & f) ^ (~e & g)
      const temp1 = (hh + S1 + ch + K[i] + w[i]) >>> 0
      const S0 = ((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10))
      const maj = (a & b) ^ (a & c) ^ (b & c)
      const temp2 = (S0 + maj) >>> 0
      hh = g; g = f; f = e; e = (d + temp1) >>> 0
      d = c; c = b; b = a; a = (temp1 + temp2) >>> 0
    }
    h[0] = (h[0] + a) >>> 0; h[1] = (h[1] + b) >>> 0
    h[2] = (h[2] + c) >>> 0; h[3] = (h[3] + d) >>> 0
    h[4] = (h[4] + e) >>> 0; h[5] = (h[5] + f) >>> 0
    h[6] = (h[6] + g) >>> 0; h[7] = (h[7] + hh) >>> 0
  }

  return {
    update(chunk) {
      const data = chunk instanceof Uint8Array ? chunk : new Uint8Array(chunk)
      totalBytes += data.length
      let pos = 0
      if (bufLen > 0) {
        const take = Math.min(64 - bufLen, data.length)
        buf.set(data.subarray(0, take), bufLen)
        bufLen += take
        pos += take
        if (bufLen === 64) {
          compress(buf, 0)
          bufLen = 0
        }
      }
      while (pos + 64 <= data.length) {
        compress(data, pos)
        pos += 64
      }
      if (pos < data.length) {
        buf.set(data.subarray(pos), 0)
        bufLen = data.length - pos
      }
    },
    digestHex() {
      const bitLen = totalBytes * 8
      buf[bufLen++] = 0x80
      if (bufLen > 56) {
        buf.fill(0, bufLen, 64)
        compress(buf, 0)
        bufLen = 0
      }
      buf.fill(0, bufLen, 56)
      const hi = Math.floor(bitLen / 0x100000000)
      const lo = bitLen >>> 0
      buf[56] = (hi >>> 24) & 0xff; buf[57] = (hi >>> 16) & 0xff
      buf[58] = (hi >>> 8) & 0xff; buf[59] = hi & 0xff
      buf[60] = (lo >>> 24) & 0xff; buf[61] = (lo >>> 16) & 0xff
      buf[62] = (lo >>> 8) & 0xff; buf[63] = lo & 0xff
      compress(buf, 0)
      let out = ""
      for (let i = 0; i < 8; i++) out += h[i].toString(16).padStart(8, "0")
      return out
    },
  }
}

// Constant-time Bearer token verification (hashes both values to 32 bytes so
// neither value nor length leaks via timing).
export async function verifyToken(authHeader, expectedToken) {
  if (!expectedToken || typeof expectedToken !== "string" || !authHeader || !authHeader.startsWith("Bearer ")) {
    return false
  }
  const provided = authHeader.slice(7)
  const [a, b] = await Promise.all([
    crypto.subtle.digest("SHA-256", encoder.encode(provided)),
    crypto.subtle.digest("SHA-256", encoder.encode(expectedToken)),
  ])
  const va = new Uint8Array(a)
  const vb = new Uint8Array(b)
  let diff = 0
  for (let i = 0; i < 32; i++) diff |= va[i] ^ vb[i]
  return diff === 0
}

// Build a framed submit body: [4-byte BE headerLen][UTF-8 JSON header][archive stream].
export function encodeSubmitFrame(headerObj, archiveStream) {
  const headerBytes = encoder.encode(JSON.stringify(headerObj))
  if (headerBytes.length > maxHeaderSize) throw Error(`submit header exceeds ${maxHeaderSize} bytes`)
  const prefix = new Uint8Array(4 + headerBytes.length)
  new DataView(prefix.buffer).setUint32(0, headerBytes.length, false)
  prefix.set(headerBytes, 4)

  const reader = archiveStream instanceof ReadableStream
    ? archiveStream.getReader()
    : null
  const rawBytes = reader ? null : (archiveStream instanceof Uint8Array ? archiveStream : new Uint8Array(archiveStream))
  let sentPrefix = false

  return new ReadableStream({
    async pull(controller) {
      if (!sentPrefix) {
        sentPrefix = true
        controller.enqueue(prefix)
        if (rawBytes) {
          if (rawBytes.length > 0) controller.enqueue(rawBytes)
          controller.close()
        }
        return
      }
      const { value, done } = await reader.read()
      if (done) {
        controller.close()
        return
      }
      controller.enqueue(value)
    },
    cancel(reason) {
      return reader?.cancel(reason)
    },
  })
}

// Parse a framed submit body without buffering the archive payload.
export async function parseSubmitFrame(bodyStream) {
  if (!bodyStream) throw final("missing request body")
  const reader = bodyStream.getReader()
  const chunks = []
  let buffered = 0

  async function readAtLeast(n) {
    while (buffered < n) {
      const { value, done } = await reader.read()
      if (done) throw final("truncated submit frame")
      const bytes = value instanceof Uint8Array ? value : new Uint8Array(value)
      if (bytes.length > 0) {
        chunks.push(bytes)
        buffered += bytes.length
      }
    }
  }

  function consume(n) {
    const out = new Uint8Array(n)
    let offset = 0
    while (offset < n) {
      const head = chunks[0]
      const need = n - offset
      if (head.length <= need) {
        out.set(head, offset)
        offset += head.length
        chunks.shift()
      } else {
        out.set(head.subarray(0, need), offset)
        chunks[0] = head.subarray(need)
        offset += need
      }
    }
    buffered -= n
    return out
  }

  await readAtLeast(4)
  const lenBytes = consume(4)
  const headerLen = new DataView(lenBytes.buffer, lenBytes.byteOffset, 4).getUint32(0, false)
  if (headerLen < 2 || headerLen > maxHeaderSize) throw final(`invalid submit header length ${headerLen}`)
  await readAtLeast(headerLen)
  const headerBytes = consume(headerLen)
  let header
  try {
    header = JSON.parse(decoder.decode(headerBytes))
  } catch {
    throw final("invalid submit header JSON")
  }
  if (!header || typeof header !== "object") throw final("invalid submit header")

  const archiveStream = new ReadableStream({
    async pull(controller) {
      if (chunks.length > 0) {
        controller.enqueue(chunks.shift())
        return
      }
      const { value, done } = await reader.read()
      if (done) {
        controller.close()
        return
      }
      controller.enqueue(value instanceof Uint8Array ? value : new Uint8Array(value))
    },
    cancel(reason) {
      return reader.cancel(reason)
    },
  })

  return { header, archiveStream }
}

// Stream bytes while enforcing an exact length (and wrapping in FixedLengthStream
// when available so R2 receives a known-length stream). Zero hashing CPU.
function streamExactSize(sourceStream, expectedSize, label = "part") {
  let total = 0
  const checker = new TransformStream({
    transform(chunk, controller) {
      const bytes = chunk instanceof Uint8Array ? chunk : new Uint8Array(chunk)
      total += bytes.length
      if (total > expectedSize) {
        controller.error(final(`${label} size mismatch: exceeded ${expectedSize}`))
        return
      }
      controller.enqueue(bytes)
    },
    flush(controller) {
      if (total !== expectedSize) {
        controller.error(final(`${label} size mismatch: got ${total}, expected ${expectedSize}`))
      }
    },
  })
  if (typeof FixedLengthStream === "function") {
    const fixed = new FixedLengthStream(expectedSize)
    const transfer = sourceStream.pipeThrough(checker).pipeTo(fixed.writable)
    return { body: fixed.readable, transfer }
  }
  const transfer = sourceStream.pipeTo(checker.writable)
  return { body: checker.readable, transfer }
}

// Stream archive bytes through an incremental SHA-256 + exact-size verifier.
// Uses Cloudflare Workers' native crypto.DigestStream when available (~0 ms JS CPU),
// falling back to the pure-JS incremental SHA-256 in Node.js (no nodejs_compat needed).
// Errors BEFORE emitting EOF if the size or SHA-256 does not match, so R2 never commits.
export function verifyAndStreamArchive(archiveStream, expectedBlob, expectedSize) {
  if (!Number.isSafeInteger(expectedSize) || expectedSize < 1 || expectedSize > maxArchiveSize) {
    throw final(`invalid archive size ${expectedSize}`)
  }
  const digestStream = typeof crypto?.DigestStream === "function" ? new crypto.DigestStream("SHA-256") : null
  const digestWriter = digestStream ? digestStream.getWriter() : null
  if (digestStream) digestStream.digest.catch(() => {})
  const hasher = digestStream ? null : createSha256()
  let total = 0
  const abortDigest = () => { digestWriter?.abort().catch(() => {}) }

  const verifier = new TransformStream({
    async transform(chunk, controller) {
      const bytes = chunk instanceof Uint8Array ? chunk : new Uint8Array(chunk)
      total += bytes.length
      if (total > expectedSize || total > maxArchiveSize) {
        abortDigest()
        controller.error(final(`archive size mismatch: exceeded ${expectedSize}`))
        return
      }
      if (digestWriter) await digestWriter.write(bytes)
      else hasher.update(bytes)
      controller.enqueue(bytes)
    },
    async flush(controller) {
      if (total !== expectedSize) {
        abortDigest()
        controller.error(final(`archive size mismatch: got ${total}, expected ${expectedSize}`))
        return
      }
      let actual
      if (digestWriter) {
        await digestWriter.close()
        actual = hex(new Uint8Array(await digestStream.digest))
      } else {
        actual = hasher.digestHex()
      }
      if (actual !== expectedBlob) {
        controller.error(final(`blob digest mismatch: got ${actual}, expected ${expectedBlob}`))
      }
    },
  })

  if (typeof FixedLengthStream === "function") {
    const fixed = new FixedLengthStream(expectedSize)
    const transfer = archiveStream.pipeThrough(verifier).pipeTo(fixed.writable).catch(err => {
      abortDigest()
      throw err
    })
    return { body: fixed.readable, transfer }
  }
  const transfer = archiveStream.pipeTo(verifier.writable).catch(err => {
    abortDigest()
    throw err
  })
  return { body: verifier.readable, transfer }
}

// Verify submitted metadata against the Worker's pinned approved.json entry.
export async function verifySubmission(header, entry, key) {
  const { recordId, plan, index, indexHash } = header
  if (typeof plan !== "string") throw final("missing plan")
  if (await sha(plan) !== entry.plan) throw final("plan mismatch")
  if (typeof index !== "string") throw final("missing index")
  const computedIndex = await sha(index)
  if (indexHash !== undefined && indexHash !== computedIndex) throw final("index mismatch")
  let pack
  try {
    pack = JSON.parse(index)
  } catch {
    throw final("invalid index JSON")
  }
  const name = entry.spec.split("@")[0]
  const expectedId = `${key}-${name}`
  if (recordId !== expectedId) throw final("wrong build")
  const record = Array.isArray(pack?.records) ? pack.records.find(r => r.id === expectedId) : null
  if (pack?.version !== 3 || !record || !hash.test(record.blob) || !hash.test(record.digest)) {
    throw final("wrong build")
  }
  if (record.identity !== undefined) {
    if (record.identity?.action?.name !== name || await sha(JSON.stringify(record.identity)) !== key) {
      throw final("identity mismatch")
    }
  }
  return record
}

// Sign anomaly.thorn.cache.v1\n<key>\n<blob><tree>\n and write v1/<key> to R2.
// Returns "published", or "exists" when another publisher wrote the key first.
export async function publish(bucket, secret, key, { blob, digest: tree, body, transfer }) {
  if (!hash.test(key) || !hash.test(blob) || !hash.test(tree) || !body) throw Error("invalid build result")
  const signer = await crypto.subtle.importKey(
    "pkcs8",
    Uint8Array.from(atob(secret), c => c.charCodeAt(0)),
    "Ed25519",
    false,
    ["sign"],
  )
  const message = encoder.encode(`anomaly.thorn.cache.v1\n${key}\n${blob}${tree}\n`)
  const sig = new Uint8Array(await crypto.subtle.sign("Ed25519", signer, message))
  const meta = blob + tree + hex(sig)
  // Both our verifying TransformStream and R2's sha256 check enforce the exact blob digest.
  const [, object] = await Promise.all([
    transfer,
    bucket.put(`v1/${key}`, body, {
      sha256: blob,
      onlyIf: { etagDoesNotMatch: "*" },
      customMetadata: { meta },
    }),
  ])
  return object ? "published" : "exists"
}

const jobKey = key => `job:${key}`
const uploadKey = (key, uploadId) => `upload:${key}:${uploadId}`
const UUID_RE = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/
const json = (data, status = 200) => new Response(JSON.stringify(data), {
  status,
  headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
})
const statusResp = status => new Response(null, { status, headers: { "Cache-Control": "no-store" } })

async function writeStatus(bucket, key, state, now, attempt, extra) {
  await bucket.put(`jobs/${key}`, JSON.stringify({ state, at: now, attempt, ...extra }))
}

const PKG_NAME_RE = /^[a-z][a-z0-9-]{0,63}$/
const PKG_VERSION_RE = /^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$/
const PKG_PLATFORM_RE = /^[a-z0-9]+(?:-[a-z0-9]+)+$/

function planVersion(rawPlan) {
  if (typeof rawPlan !== "string") return ""
  try {
    const p = JSON.parse(rawPlan)
    const step = p?.steps?.[p?.roots?.[0]]
    const v = step?.version || step?.action?.version
    return typeof v === "string" ? v : ""
  } catch {
    return ""
  }
}

async function writePointers(bucket, key, entry, version, now) {
  if (!entry?.spec) return false
  const [name, pinned] = entry.spec.split("@")
  const platform = entry.platform || "linux-amd64"
  const ver = version || entry.version || pinned || ""
  if (!PKG_NAME_RE.test(name) || !PKG_PLATFORM_RE.test(platform)) return false
  const payload = JSON.stringify({ key, name, version: ver, platform, at: now })
  const opts = { customMetadata: { key } }
  let wrote = false
  if (ver && !ver.includes("..") && PKG_VERSION_RE.test(ver)) {
    await bucket.put(`pkg/${name}/${ver}/${platform}`, payload, opts)
    wrote = true
  }
  if (!pinned) {
    await bucket.put(`pkg/${name}/latest/${platform}`, payload, opts)
    wrote = true
  }
  return wrote
}

export async function enqueue({ storage, bucket, catalog, key, now = Date.now() }) {
  if (!approved(catalog, key)) return false
  if (await bucket.head(`v1/${key}`)) return false
  let enqueued = false
  await storage.transaction(async tx => {
    const existing = await tx.get(jobKey(key))
    if (existing) {
      if (existing.state === "queued" || existing.state === "published") return
      if (existing.state === "leased" && existing.leaseExpiresAt > now) return
      if (existing.state === "failed" && existing.cooldownUntil > now) return
    }
    await tx.put(jobKey(key), {
      key,
      state: "queued",
      queuedAt: now,
      attempt: 0,
    })
    enqueued = true
  })
  if (enqueued) await writeStatus(bucket, key, "queued", now, 0)
  return enqueued
}

export async function claim({ storage, bucket, catalog, release = null, platforms = [DEFAULT_PLATFORM], now = Date.now() }) {
  const allowed = new Set(platforms)
  const entries = await storage.list({ prefix: "job:" })
  const queued = []
  const expired = []

  for (const [, job] of entries) {
    if (!approved(catalog, job.key)) continue
    if (job.state === "leased" && job.leaseExpiresAt <= now) {
      expired.push(job)
    } else if (job.state === "queued") {
      queued.push(job)
    }
  }

  for (const job of expired) {
    if ((job.attempt ?? 0) >= maxAttempts) {
      const failed = {
        ...job,
        state: "failed",
        error: "lease expired",
        log: "",
        at: now,
        cooldownUntil: now + cooldown,
      }
      delete failed.leaseId
      delete failed.leaseExpiresAt
      await storage.put(jobKey(job.key), failed)
      await writeStatus(bucket, job.key, "failed", now, failed.attempt, { error: "lease expired", log: "" })
    } else {
      const requeued = {
        key: job.key,
        state: "queued",
        queuedAt: job.queuedAt ?? now,
        attempt: job.attempt ?? 0,
      }
      await storage.put(jobKey(job.key), requeued)
      queued.push(requeued)
    }
  }

  queued.sort((a, b) => (a.queuedAt ?? 0) - (b.queuedAt ?? 0))

  for (const candidate of queued) {
    if (!allowed.has(entryRunsOn(catalog[candidate.key]))) continue
    if (await bucket.head(`v1/${candidate.key}`)) {
      await storage.put(jobKey(candidate.key), {
        key: candidate.key,
        state: "published",
        at: now,
        attempt: candidate.attempt ?? 0,
      })
      await writeStatus(bucket, candidate.key, "exists", now, candidate.attempt ?? 0)
      continue
    }
    const leaseId = crypto.randomUUID()
    let claimed = null
    await storage.transaction(async tx => {
      const fresh = await tx.get(jobKey(candidate.key))
      if (!fresh || fresh.state !== "queued") return
      claimed = {
        key: fresh.key,
        state: "leased",
        queuedAt: fresh.queuedAt,
        leaseId,
        leasedAt: now,
        leaseExpiresAt: now + leaseTtl,
        attempt: (fresh.attempt ?? 0) + 1,
      }
      await tx.put(jobKey(candidate.key), claimed)
    })
    if (claimed) {
      const rawEntry = catalog[claimed.key]
      await writeStatus(bucket, claimed.key, "building", now, claimed.attempt, { leaseId })
      return {
        key: claimed.key,
        entry: {
          ...rawEntry,
          platform: entryPlatform(rawEntry),
          runsOn: entryRunsOn(rawEntry),
        },
        leaseId,
        leaseExpiresAt: claimed.leaseExpiresAt,
        ...(release ? { release } : {}),
      }
    }
  }
  return null
}

export async function queueStatus({ storage, catalog }) {
  const entries = await storage.list({ prefix: "job:" })
  const platforms = {}
  const totals = { queued: 0, leased: 0, failed: 0, published: 0 }
  for (const [, job] of entries) {
    if (!job || !approved(catalog, job.key)) continue
    if (!Object.hasOwn(totals, job.state)) continue
    const host = entryRunsOn(catalog[job.key])
    if (!Object.hasOwn(platforms, host)) {
      platforms[host] = { queued: 0, leased: 0, failed: 0, published: 0 }
    }
    platforms[host][job.state] += 1
    totals[job.state] += 1
  }
  return { platforms, totals }
}

export async function heartbeat({ storage, bucket, catalog, key, leaseId, now = Date.now() }) {
  if (!approved(catalog, key)) return { status: 404 }
  let result = { status: 409 }
  let timedOutAttempt = null
  await storage.transaction(async tx => {
    const job = await tx.get(jobKey(key))
    if (!job || job.state !== "leased" || !leaseId || job.leaseId !== leaseId) {
      result = { status: 409 }
      return
    }
    if (now - job.leasedAt > limit) {
      timedOutAttempt = job.attempt
      await tx.put(jobKey(key), {
        key,
        state: "failed",
        error: "timed out",
        log: "",
        at: now,
        attempt: job.attempt,
        cooldownUntil: now + cooldown,
      })
      result = { status: 410 }
      return
    }
    const leaseExpiresAt = now + leaseTtl
    await tx.put(jobKey(key), { ...job, leaseExpiresAt })
    result = { status: 200, leaseExpiresAt }
  })
  if (timedOutAttempt !== null) {
    await writeStatus(bucket, key, "failed", now, timedOutAttempt, { error: "timed out", log: "" })
  }
  return result
}

export async function fail({ storage, bucket, catalog, key, leaseId, error = "build failed", log = "", now = Date.now() }) {
  if (!approved(catalog, key)) return { status: 404 }
  const cleanError = String(error ?? "build failed").slice(0, 500)
  const cleanLog = String(log ?? "").slice(-2000)
  let status = 200
  let attempt = 1
  await storage.transaction(async tx => {
    const job = await tx.get(jobKey(key))
    if (job && job.state === "leased" && job.leaseExpiresAt > now && leaseId !== job.leaseId) {
      status = 409
      return
    }
    attempt = job?.attempt ?? 1
    await tx.put(jobKey(key), {
      key,
      state: "failed",
      error: cleanError,
      log: cleanLog,
      at: now,
      attempt,
      cooldownUntil: now + cooldown,
    })
  })
  if (status !== 200) return { status }
  console.error(JSON.stringify({ key, spec: catalog[key].spec, error: cleanError, log: cleanLog }))
  await writeStatus(bucket, key, "failed", now, attempt, { error: cleanError, log: cleanLog })
  return { status: 200 }
}

export async function submit({ storage, bucket, catalog, secret, key, archiveSize, bodyStream, now = Date.now() }) {
  if (!approved(catalog, key)) return { status: 404 }
  if (!Number.isSafeInteger(archiveSize) || archiveSize < 1 || archiveSize > maxArchiveSize) {
    return { status: 400, body: { error: `invalid archive size ${archiveSize}` } }
  }

  let parsed
  try {
    parsed = await parseSubmitFrame(bodyStream)
  } catch (err) {
    return { status: 422, body: { error: err.message } }
  }
  const { header, archiveStream } = parsed
  const cancelBody = () => archiveStream.cancel().catch(() => {})

  const existing = await storage.get(jobKey(key))
  if (existing && existing.state === "leased" && existing.leaseExpiresAt > now && header.leaseId !== existing.leaseId) {
    await cancelBody()
    return { status: 409, body: { error: "lease mismatch" } }
  }

  if (await bucket.head(`v1/${key}`)) {
    await cancelBody()
    const attempt = existing?.attempt ?? 0
    await storage.put(jobKey(key), { key, state: "published", at: now, attempt })
    await writeStatus(bucket, key, "exists", now, attempt)
    return { status: 200, body: { state: "exists", key } }
  }

  let record
  try {
    record = await verifySubmission(header, catalog[key], key)
  } catch (err) {
    await cancelBody()
    return { status: 422, body: { error: err.message } }
  }

  try {
    const { body, transfer } = verifyAndStreamArchive(archiveStream, record.blob, archiveSize)
    const state = await publish(bucket, secret, key, {
      blob: record.blob,
      digest: record.digest,
      body,
      transfer,
    })
    const attempt = existing?.attempt ?? 1
    await storage.put(jobKey(key), { key, state: "published", at: now, attempt })
    await writeStatus(bucket, key, state, now, attempt)
    await writePointers(bucket, key, catalog[key], planVersion(header.plan), now)
    return { status: 200, body: { state, key, blob: record.blob, digest: record.digest } }
  } catch (err) {
    return { status: err.final ? 422 : 500, body: { error: err.message } }
  }
}

function isLeaseMismatch(existing, leaseId, now, upload = null) {
  if (upload?.leaseId && leaseId !== upload.leaseId) return true
  if (existing && existing.state === "leased" && existing.leaseExpiresAt > now && leaseId !== existing.leaseId) {
    return true
  }
  return false
}

// Start a staged R2 multipart upload (no signature is created until complete()
// verifies the assembled object's exact size and R2 enforces its SHA-256).
export async function submitInit({ storage, bucket, catalog, key, header, now = Date.now() }) {
  if (!approved(catalog, key)) return { status: 404 }
  if (!header || typeof header !== "object") return { status: 400, body: { error: "invalid JSON body" } }
  const { archiveSize, partCount } = header
  if (!Number.isSafeInteger(archiveSize) || archiveSize < 1 || archiveSize > maxArchiveSize) {
    return { status: 400, body: { error: `invalid archive size ${archiveSize}` } }
  }
  if (!Number.isSafeInteger(partCount) || partCount < 1 || partCount > maxPartCount || partCount > archiveSize) {
    return { status: 400, body: { error: `invalid part count ${partCount}` } }
  }

  const existing = await storage.get(jobKey(key))
  if (isLeaseMismatch(existing, header.leaseId, now)) {
    return { status: 409, body: { error: "lease mismatch" } }
  }

  if (await bucket.head(`v1/${key}`)) {
    const attempt = existing?.attempt ?? 0
    await storage.put(jobKey(key), { key, state: "published", at: now, attempt })
    await writeStatus(bucket, key, "exists", now, attempt)
    return { status: 200, body: { state: "exists", key } }
  }

  let record
  try {
    record = await verifySubmission(header, catalog[key], key)
  } catch (err) {
    return { status: 422, body: { error: err.message } }
  }

  const uploadId = crypto.randomUUID()
  const stagingKey = `staging/${key}-${uploadId}`
  const mpu = await bucket.createMultipartUpload(stagingKey)
  await storage.put(uploadKey(key, uploadId), {
    uploadId,
    r2UploadId: mpu.uploadId,
    stagingKey,
    key,
    leaseId: header.leaseId ?? null,
    blob: record.blob,
    digest: record.digest,
    version: planVersion(header.plan),
    archiveSize,
    partCount,
    parts: {},
    createdAt: now,
  })
  return { status: 200, body: { state: "uploading", key, uploadId, partCount } }
}

export async function submitPart({ storage, bucket, catalog, key, uploadId, leaseId, partNumber, partSize, bodyStream, now = Date.now() }) {
  const cancelBody = () => bodyStream?.cancel?.().catch(() => {})
  if (!approved(catalog, key)) {
    await cancelBody()
    return { status: 404 }
  }
  if (typeof uploadId !== "string" || !UUID_RE.test(uploadId)) {
    await cancelBody()
    return { status: 400, body: { error: "invalid uploadId" } }
  }
  const upload = await storage.get(uploadKey(key, uploadId))
  if (!upload) {
    await cancelBody()
    return { status: 404, body: { error: "upload not found" } }
  }
  const existing = await storage.get(jobKey(key))
  if (isLeaseMismatch(existing, leaseId, now, upload)) {
    await cancelBody()
    return { status: 409, body: { error: "lease mismatch" } }
  }
  if (!Number.isSafeInteger(partNumber) || partNumber < 1 || partNumber > upload.partCount) {
    await cancelBody()
    return { status: 400, body: { error: `invalid part number ${partNumber}` } }
  }
  if (!Number.isSafeInteger(partSize) || partSize < 1 || partSize > maxPartSize || partSize > upload.archiveSize) {
    await cancelBody()
    return { status: 400, body: { error: `invalid part size ${partSize}` } }
  }
  if (!bodyStream) {
    return { status: 400, body: { error: "missing request body" } }
  }

  try {
    const mpu = bucket.resumeMultipartUpload(upload.stagingKey, upload.r2UploadId)
    const { body, transfer } = streamExactSize(bodyStream, partSize, "part")
    const [, uploaded] = await Promise.all([
      transfer,
      mpu.uploadPart(partNumber, body),
    ])
    let saved = false
    await storage.transaction(async tx => {
      const fresh = await tx.get(uploadKey(key, uploadId))
      if (!fresh) return
      fresh.parts[partNumber] = { partNumber, etag: uploaded.etag, size: partSize }
      await tx.put(uploadKey(key, uploadId), fresh)
      saved = true
    })
    if (!saved) return { status: 404, body: { error: "upload not found" } }
    return { status: 200, body: { ok: true, partNumber, etag: uploaded.etag, size: partSize } }
  } catch (err) {
    return { status: err.final ? 422 : 500, body: { error: err.message } }
  }
}

export async function submitComplete({ storage, bucket, catalog, secret, key, uploadId, leaseId, now = Date.now() }) {
  if (!approved(catalog, key)) return { status: 404 }
  if (typeof uploadId !== "string" || !UUID_RE.test(uploadId)) {
    return { status: 400, body: { error: "invalid uploadId" } }
  }
  const uKey = uploadKey(key, uploadId)
  const upload = await storage.get(uKey)
  if (!upload) return { status: 404, body: { error: "upload not found" } }

  const existing = await storage.get(jobKey(key))
  if (isLeaseMismatch(existing, leaseId, now, upload)) {
    return { status: 409, body: { error: "lease mismatch" } }
  }

  const mpu = bucket.resumeMultipartUpload(upload.stagingKey, upload.r2UploadId)
  const abortAndClear = async () => {
    await mpu.abort().catch(() => {})
    await bucket.delete(upload.stagingKey).catch(() => {})
    await storage.delete(uKey)
  }

  const orderedParts = []
  let totalSize = 0
  for (let n = 1; n <= upload.partCount; n++) {
    const part = upload.parts[n]
    if (!part || !part.etag) {
      await abortAndClear()
      return { status: 422, body: { error: `missing part ${n}` } }
    }
    orderedParts.push({ partNumber: n, etag: part.etag })
    totalSize += part.size
  }
  if (totalSize !== upload.archiveSize) {
    await abortAndClear()
    return { status: 422, body: { error: `archive size mismatch: got ${totalSize}, expected ${upload.archiveSize}` } }
  }

  if (await bucket.head(`v1/${key}`)) {
    await abortAndClear()
    const attempt = existing?.attempt ?? 0
    await storage.put(jobKey(key), { key, state: "published", at: now, attempt })
    await writeStatus(bucket, key, "exists", now, attempt)
    return { status: 200, body: { state: "exists", key } }
  }

  try {
    await mpu.complete(orderedParts)
  } catch (err) {
    await abortAndClear()
    return { status: 422, body: { error: `multipart complete failed: ${err.message}` } }
  }

  try {
    const staged = await bucket.get(upload.stagingKey)
    if (!staged) throw final("staged archive missing")
    if (staged.size !== upload.archiveSize) {
      await staged.body?.cancel?.().catch(() => {})
      throw final(`archive size mismatch: got ${staged.size}, expected ${upload.archiveSize}`)
    }
    // Stream the staged object directly to v1/<key>: R2 natively enforces both
    // sha256 === upload.blob and onlyIf: { etagDoesNotMatch: "*" } atomically
    // before committing the signed object (zero JS hashing CPU).
    const state = await publish(bucket, secret, key, {
      blob: upload.blob,
      digest: upload.digest,
      body: staged.body,
      transfer: Promise.resolve(),
    })
    const attempt = existing?.attempt ?? 1
    await storage.put(jobKey(key), { key, state: "published", at: now, attempt })
    await writeStatus(bucket, key, state, now, attempt)
    await writePointers(bucket, key, catalog[key], upload.version, now)
    return { status: 200, body: { state, key, blob: upload.blob, digest: upload.digest } }
  } catch (err) {
    if (err.final) return { status: 422, body: { error: err.message } }
    if (/sha-?256|checksum|digest/i.test(err.message ?? "")) {
      return { status: 422, body: { error: `blob digest mismatch: ${err.message}` } }
    }
    return { status: 500, body: { error: err.message } }
  } finally {
    await bucket.delete(upload.stagingKey).catch(() => {})
    await storage.delete(uKey)
  }
}

export async function submitAbort({ storage, bucket, catalog, key, uploadId, leaseId, now = Date.now() }) {
  if (!approved(catalog, key)) return { status: 404 }
  if (typeof uploadId !== "string" || !UUID_RE.test(uploadId)) {
    return { status: 400, body: { error: "invalid uploadId" } }
  }
  const uKey = uploadKey(key, uploadId)
  const upload = await storage.get(uKey)
  if (!upload) return { status: 404, body: { error: "upload not found" } }

  const existing = await storage.get(jobKey(key))
  if (isLeaseMismatch(existing, leaseId, now, upload)) {
    return { status: 409, body: { error: "lease mismatch" } }
  }

  const mpu = bucket.resumeMultipartUpload(upload.stagingKey, upload.r2UploadId)
  await mpu.abort().catch(() => {})
  await bucket.delete(upload.stagingKey).catch(() => {})
  await storage.delete(uKey)
  return { status: 200, body: { ok: true } }
}

export async function handleRequest(req, { storage, bucket, catalog, secret, token, release = null, now = Date.now() }) {
  if (req.method !== "POST") return statusResp(404)
  const raw = new URL(req.url).pathname
  const pathname = raw.startsWith("/thorn/builder/") ? raw.slice("/thorn/builder".length) : raw

  if (pathname.startsWith("/internal/")) {
    if (!token) return statusResp(503)
    if (!await verifyToken(req.headers.get("Authorization"), token)) return statusResp(401)

    if (pathname === "/internal/claim") {
      let platforms = [DEFAULT_PLATFORM]
      const rawBody = await req.text()
      if (rawBody.trim()) {
        let payload
        try {
          payload = JSON.parse(rawBody)
        } catch {
          return json({ error: "invalid JSON body" }, 400)
        }
        if (payload?.platforms !== undefined) {
          if (!Array.isArray(payload.platforms) || payload.platforms.length === 0 ||
              !payload.platforms.every(p => typeof p === "string" && PLATFORM_RE.test(p))) {
            return json({ error: "invalid platforms" }, 400)
          }
          platforms = [...new Set(payload.platforms)]
        }
      }
      const claimed = await claim({ storage, bucket, catalog, release, platforms, now })
      return claimed ? json(claimed, 200) : statusResp(204)
    }

    if (pathname === "/internal/queue-status") {
      return json(await queueStatus({ storage, catalog }), 200)
    }

    const hb = /^\/internal\/heartbeat\/([a-f0-9]{64})$/.exec(pathname)
    if (hb) {
      let leaseId = req.headers.get("X-Lease-Id")
      if (!leaseId) {
        const payload = await req.json().catch(() => null)
        leaseId = payload?.leaseId
      }
      const res = await heartbeat({ storage, bucket, catalog, key: hb[1], leaseId, now })
      return res.status === 200 ? json({ ok: true, leaseExpiresAt: res.leaseExpiresAt }, 200) : statusResp(res.status)
    }

    const subInit = /^\/internal\/submit\/([a-f0-9]{64})\/init$/.exec(pathname)
    if (subInit) {
      const header = await req.json().catch(() => null)
      const res = await submitInit({ storage, bucket, catalog, key: subInit[1], header, now })
      return res.body ? json(res.body, res.status) : statusResp(res.status)
    }

    const subPart = /^\/internal\/submit\/([a-f0-9]{64})\/part\/([1-9][0-9]*)$/.exec(pathname)
    if (subPart) {
      const uploadId = req.headers.get("X-Upload-Id")
      const leaseId = req.headers.get("X-Lease-Id") ?? undefined
      const partSize = Number(req.headers.get("X-Part-Size") ?? req.headers.get("Content-Length"))
      const res = await submitPart({
        storage,
        bucket,
        catalog,
        key: subPart[1],
        uploadId,
        leaseId,
        partNumber: Number(subPart[2]),
        partSize,
        bodyStream: req.body,
        now,
      })
      return res.body ? json(res.body, res.status) : statusResp(res.status)
    }

    const subComplete = /^\/internal\/submit\/([a-f0-9]{64})\/complete$/.exec(pathname)
    if (subComplete) {
      const payload = await req.json().catch(() => ({}))
      const res = await submitComplete({
        storage,
        bucket,
        catalog,
        secret,
        key: subComplete[1],
        uploadId: payload?.uploadId ?? req.headers.get("X-Upload-Id"),
        leaseId: payload?.leaseId ?? req.headers.get("X-Lease-Id") ?? undefined,
        now,
      })
      return res.body ? json(res.body, res.status) : statusResp(res.status)
    }

    const subAbort = /^\/internal\/submit\/([a-f0-9]{64})\/abort$/.exec(pathname)
    if (subAbort) {
      const payload = await req.json().catch(() => ({}))
      const res = await submitAbort({
        storage,
        bucket,
        catalog,
        key: subAbort[1],
        uploadId: payload?.uploadId ?? req.headers.get("X-Upload-Id"),
        leaseId: payload?.leaseId ?? req.headers.get("X-Lease-Id") ?? undefined,
        now,
      })
      return res.body ? json(res.body, res.status) : statusResp(res.status)
    }

    const sub = /^\/internal\/submit\/([a-f0-9]{64})$/.exec(pathname)
    if (sub) {
      const archiveSize = Number(req.headers.get("X-Archive-Size"))
      const res = await submit({
        storage, bucket, catalog, secret, key: sub[1], archiveSize, bodyStream: req.body, now,
      })
      return res.body ? json(res.body, res.status) : statusResp(res.status)
    }

    const fl = /^\/internal\/fail\/([a-f0-9]{64})$/.exec(pathname)
    if (fl) {
      const payload = await req.json().catch(() => ({}))
      const res = await fail({
        storage,
        bucket,
        catalog,
        key: fl[1],
        leaseId: payload?.leaseId ?? req.headers.get("X-Lease-Id"),
        error: payload?.error,
        log: payload?.log,
        now,
      })
      return res.status === 200 ? json({ ok: true }, 200) : statusResp(res.status)
    }

    if (pathname === "/internal/sync-pointers") {
      let synced = 0
      for (const [k, entry] of Object.entries(catalog)) {
        if (!approved(catalog, k)) continue
        if (!await bucket.head(`v1/${k}`)) continue
        if (await writePointers(bucket, k, entry, entry.version, now)) synced++
      }
      return json({ synced }, 200)
    }

    if (pathname === "/internal/requeue-failed") {
      let onlyKeys = null
      const raw = await req.text()
      if (raw.trim()) {
        const body = JSON.parse(raw)
        if (Array.isArray(body?.keys)) onlyKeys = new Set(body.keys)
      }
      const entries = await storage.list({ prefix: "job:" })
      const requeued = []
      for (const [k, job] of entries) {
        if (job?.state !== "failed" || !approved(catalog, job.key)) continue
        if (onlyKeys && !onlyKeys.has(job.key)) continue
        if (await bucket.head(`v1/${job.key}`)) continue
        await storage.put(k, { key: job.key, state: "queued", queuedAt: now, attempt: 0 })
        await writeStatus(bucket, job.key, "queued", now, 0)
        requeued.push(job.key)
      }
      return json({ requeued }, 200)
    }

    return statusResp(404)
  }

  const key = pathname.slice(1)
  if (!approved(catalog, key)) return statusResp(404)
  await enqueue({ storage, bucket, catalog, key, now })
  return statusResp(202)
}