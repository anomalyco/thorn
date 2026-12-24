import { DurableObject } from "cloudflare:workers"
import catalog from "./image/approved.json"
import release from "./image/release.json"
import { approved, handleRequest } from "./jobs.mjs"

export default {
  fetch(req, env) {
    if (req.method !== "POST") return new Response(null, { status: 404 })
    const raw = new URL(req.url).pathname
    const pathname = raw.startsWith("/thorn/builder/") ? raw.slice("/thorn/builder".length) : raw
    if (pathname.startsWith("/internal/")) {
      return env.BUILDER.getByName("queue").fetch(req)
    }
    const key = pathname.slice(1)
    if (!approved(catalog, key)) return new Response(null, { status: 404 })
    return env.BUILDER.getByName("queue").fetch(req)
  },
}

// Single coordinator Durable Object managing the build queue, leases,
// independent verification, Ed25519 signing, and R2 publication.
export class Builder extends DurableObject {
  fetch(req) {
    return handleRequest(req, {
      storage: this.ctx.storage,
      bucket: this.env.CACHE,
      catalog,
      release,
      secret: this.env.CACHE_BUILD_SIGNING_KEY,
      token: this.env.BUILDER_TOKEN,
    })
  }
}