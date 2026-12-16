const hash = /^[a-f0-9]{64}$/
export const approved = (catalog, key) => hash.test(key) && Object.hasOwn(catalog, key)

export async function publish(bucket, secret, key, result) {
  if (result.status !== 200) throw Error(`builder HTTP ${result.status}: ${(await result.text()).slice(0, 80)}`)
  const blob = result.headers.get("x-thorn-blob")
  const tree = result.headers.get("x-thorn-tree")
  const size = Number(result.headers.get("content-length"))
  if (!hash.test(key) || !hash.test(blob) || !hash.test(tree) || !result.body ||
      !Number.isSafeInteger(size) || size < 1 || size > 100000000) throw Error("invalid build result")
  const signer = await crypto.subtle.importKey("pkcs8", Uint8Array.from(atob(secret), c => c.charCodeAt(0)), "Ed25519", false, ["sign"])
  const message = new TextEncoder().encode(`anomaly.thorn.cache.v1\n${key}\n${blob}${tree}\n`)
  const sig = new Uint8Array(await crypto.subtle.sign("Ed25519", signer, message))
  const meta = blob + tree + Array.from(sig, b => b.toString(16).padStart(2, "0")).join("")
  // R2 validates the stream against sha256 before committing the signature.
  await bucket.put(`v1/${key}`, result.body, {
    sha256: blob, onlyIf: { etagDoesNotMatch: "*" }, customMetadata: { meta },
  })
}
