import { DurableObject } from "cloudflare:workers"
import catalog from "./image/approved.json"
import { approved, build, publish, schedule } from "./jobs.mjs"

export default {
  fetch(req, env) {
    const key = new URL(req.url).pathname.slice(1)
    if (req.method !== "POST" || !approved(catalog, key)) return new Response(null, { status: 404 })
    return env.BUILDER.getByName(key).fetch(req)
  },
}

// One object and one alarm per build key. Cloudflare serializes alarm
// deliveries for that object and retries thrown errors with backoff.
export class Builder extends DurableObject {
  async fetch(req) {
    await schedule(this.ctx.storage, new URL(req.url).pathname.slice(1))
    return new Response(null, { status: 202 })
  }

  async alarm({ retryCount }) {
    const { storage, container } = this.ctx
    const key = await storage.get("key")
    const bucket = this.env.CACHE
    if (!approved(catalog, key) || await bucket.head(`v1/${key}`)) return
    const status = state => bucket.put(`jobs/${key}`, JSON.stringify({ state, at: Date.now(), attempt: retryCount + 1 }))
    try {
      await status("building")
      if (container.running) await container.destroy()
      container.start({ enableInternet: true })
      const record = await build(container, catalog[key], key)
      await publish(bucket, this.env.CACHE_BUILD_SIGNING_KEY, key, record)
      await status("published")
    } catch (error) {
      await status(error.message.slice(0, 140))
      throw error
    } finally {
      if (container.running) await container.destroy()
    }
  }
}
