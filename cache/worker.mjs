export const publicKey = "177c94aac5a8e545b247dca1fc6461f50e12805d93b8a330782b882e43c38a3b"
const bytes = hex => Uint8Array.from(hex.match(/../g), pair => parseInt(pair, 16))
const reply = status => new Response(null, { status, headers: { "Cache-Control": "no-store" } })

export async function serve(request, bucket, key) {
  const { pathname } = new URL(request.url)
  // v0.3.0 uses the previous URL and doesn't follow redirects.
  const legacy = pathname.startsWith("/labs/")
  const match = /^\/thorn-cache\/v1\/([0-9a-f]{64})\.(meta|tar\.zst)$/.exec(legacy ? pathname.slice(5) : pathname)
  if (!match) return reply(404)
  if (legacy && request.method !== "GET" && request.method !== "HEAD") return reply(405)
  const [, id, type] = match
  const object = `v1/${id}`
  if (request.method === "PUT" && type === "tar.zst") {
    const meta = request.headers.get("X-Thorn-Meta")
    if (!meta || !/^[0-9a-f]{256}$/.test(meta)) return reply(403)
    const message = new TextEncoder().encode(`anomaly.thorn.cache.v1\n${id}\n${meta.slice(0, 128)}\n`)
    const signer = await crypto.subtle.importKey("raw", bytes(key), "Ed25519", false, ["verify"])
    if (!await crypto.subtle.verify("Ed25519", signer, bytes(meta.slice(128)), message)) return reply(403)
    const size = Number(request.headers.get("Content-Length"))
    if (!request.body || !Number.isSafeInteger(size) || size < 1 || size > 100000000) return reply(413)
    // One conditional write commits the signed metadata and verified bytes together.
    const result = await bucket.put(object, request.body, {
      sha256: meta.slice(0, 64),
      onlyIf: { etagDoesNotMatch: "*" },
      customMetadata: { meta },
    })
    return reply(result ? 201 : 409)
  }
  if (request.method !== "GET" && request.method !== "HEAD") return reply(405)
  const info = type === "meta"
  const item = info || request.method === "HEAD" ? await bucket.head(object) : await bucket.get(object)
  if (!item) return reply(404)
  const body = info ? item.customMetadata.meta : item.body
  return new Response(request.method === "HEAD" ? null : body, {
    headers: {
      "Cache-Control": "public, max-age=31536000, immutable",
      "Content-Type": "application/octet-stream",
      "X-Content-Type-Options": "nosniff",
    },
  })
}

export default {
  fetch(request, env) {
    return serve(request, env.CACHE, publicKey)
  },
}
