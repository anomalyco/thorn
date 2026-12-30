export const publicKey = "177c94aac5a8e545b247dca1fc6461f50e12805d93b8a330782b882e43c38a3b"
const bytes = hex => Uint8Array.from(hex.match(/../g), pair => parseInt(pair, 16))
const reply = status => new Response(null, { status, headers: { "Cache-Control": "no-store" } })

export async function serve(request, bucket, key, onMiss) {
  const { pathname } = new URL(request.url)
  const pkg = /^\/thorn\/cache\/v1\/pkg\/([a-z][a-z0-9-]{0,63})\/([A-Za-z0-9][A-Za-z0-9._+-]{0,63})\/([a-z0-9]+(?:-[a-z0-9]+)+)\.(meta|tar\.zst)$/.exec(pathname)
  if (pkg) {
    if (request.method !== "GET" && request.method !== "HEAD") return reply(405)
    const [, name, version, platform, type] = pkg
    if (version.includes("..")) return reply(404)
    const ptr = await bucket.head(`pkg/${name}/${version}/${platform}`)
    const target = ptr?.customMetadata?.key
    if (!target || !/^[0-9a-f]{64}$/.test(target)) return reply(404)
    return new Response(null, {
      status: 302,
      headers: {
        Location: `/thorn/cache/v1/${target}.${type}`,
        "Cache-Control": "public, max-age=60",
        "X-Content-Type-Options": "nosniff",
      },
    })
  }
  const match = /^\/thorn\/cache\/v1\/([0-9a-f]{64})\.(meta|tar\.zst)$/.exec(pathname)
  if (!match) return reply(404)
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
  if (!item) {
    if (info && request.method === "GET") onMiss?.(id)
    return reply(404)
  }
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
  // Hits are immutable, so keep them in the edge cache keyed without the query string.
  async fetch(request, env, ctx, cache = caches.default) {
    const url = new URL(request.url)
    const key = request.method === "GET" && new Request(url.origin + url.pathname)
    const hit = key && await cache.match(key)
    if (hit) return hit
    const ip = request.headers.get("CF-Connecting-IP") ?? ""
    if (env.LIMIT && !(await env.LIMIT.limit({ key: ip })).success) return reply(429)
    const response = await serve(request, env.CACHE, env.PUBLIC_KEY || publicKey, id => {
      ctx.waitUntil(env.BUILDS.fetch(`https://builder/${id}`, { method: "POST" }).catch(() => {}))
    })
    if (key && response.status === 200) ctx.waitUntil(cache.put(key, response.clone()))
    return response
  },
}
