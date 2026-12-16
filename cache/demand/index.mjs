import { DurableObject } from "cloudflare:workers"
import catalog from "./image/approved.json"
import { advance, approved, idle, schedule } from "./jobs.mjs"

export default {
  fetch(req, env) {
    const key = new URL(req.url).pathname.slice(1)
    if (req.method !== "POST" || !approved(catalog, key)) return new Response(null, { status: 404 })
    return env.BUILDER.getByName(key).fetch(req)
  },
}

// One object, container and alarm per build key. The container runs the build
// as its entrypoint; alarms only poll it and publish the result.
export class Builder extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env)
    if (ctx.container?.running) ctx.blockConcurrencyWhile(() => ctx.container.setInactivityTimeout(idle))
  }

  async fetch(req) {
    await schedule(this.ctx.storage, new URL(req.url).pathname.slice(1))
    return new Response(null, { status: 202 })
  }

  async alarm() {
    const { storage, container } = this.ctx
    const key = await storage.get("key")
    if (!approved(catalog, key)) return
    const next = await advance({
      storage, container, bucket: this.env.CACHE, secret: this.env.CACHE_BUILD_SIGNING_KEY, key, entry: catalog[key],
    })
    if (next) await storage.setAlarm(next)
  }
}
