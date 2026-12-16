import { enqueue, drainOne } from "./queue.mjs"
import { DurableObject } from "cloudflare:workers"
import catalog from "./image/approved.json"
import { publish, approved } from "./jobs.mjs"

// No route, workers.dev or preview URLs. The public cache passes only the key.
export default {
  async fetch(req, env) {
    const key = new URL(req.url).pathname.slice(1)
    if (req.method !== "POST" || !approved(catalog, key)) return new Response(null, { status: 404 })
    return env.BUILDER.getByName("linux-x64").fetch(req)
  },
}

// One durable FIFO, at most one job per catalog entry. Alarms outlive the
// original request and recover interrupted jobs. Never wait for a build on GET.
export class Builder extends DurableObject {
  async fetch(req) {
    const key = new URL(req.url).pathname.slice(1)
    if (!approved(catalog, key)) return new Response(null, { status: 404 })
    await enqueue(this.ctx.storage, key)
    return new Response(null, { status: 202 })
  }

  async alarm() {
    return drainOne(this.ctx.storage, async (key, attempt) => {
      const bucket = this.env.CACHE
      if (!approved(catalog, key) || await bucket.head(`v1/${key}`)) return
      const status = state => bucket.put(`jobs/${key}`, JSON.stringify({ state, at: Date.now(), attempt }))
      try {
        await status("building")
        const result = await this.build(key)
        await publish(bucket, this.env.CACHE_BUILD_SIGNING_KEY, key, result)
        await status("published")
      } catch (error) {
        await status(String(error.message).slice(0, 140))
        throw error
      } finally {
        const container = this.ctx.container
        if (container.running) await container.destroy()
      }
    })
  }

  async build(key) {
    const container = this.ctx.container
    if (!container.running) container.start({ enableInternet: true })
    await container.setInactivityTimeout(14 * 60_000)
    const port = container.getTcpPort(8080)
    for (let i = 0; i < 90; i++) {
      const ready = await port.fetch("http://container/ready", { signal: AbortSignal.timeout(2000) }).catch(() => null)
      if (ready?.ok) return port.fetch(`http://container/build/${key}`, { method: "POST", signal: AbortSignal.timeout(780_000) })
      await new Promise(resolve => setTimeout(resolve, 500))
    }
    throw Error("container failed to start")
  }
}
