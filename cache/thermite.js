if (thermite.stage !== "production") throw new Error("use --stage production")

const cf = thermite.plugin("github.com/anomalyco/thermite/plugins/cloudflare@cdf23f6282a770307c2e441a2bddd00e19e9dbf6", { accountId: "15d29c8639fd3733b1b5486a2acfd968" })
const zone = cf.zones.getZone({ name: "anoma.ly" })

// thermite.lock keeps this stack's state here. The lock rule makes every
// revision write-once, which is what stops concurrent writers.
const state = cf.r2.Bucket("state", {
  name: "thermite-state",
}, { adopt: "thermite-state", protect: true })

cf.r2.BucketLock("state-lock", {
  bucketName: state.name,
  rules: [{ id: "thermite-state-revisions", enabled: true, prefix: "thermite-v1/", condition: { type: "Indefinite" } }],
}, { protect: true })

const bucket = cf.r2.Bucket("artifacts", {
  name: "thorn-global-cache-v1",
}, { adopt: "thorn-global-cache-v1", protect: true })

// cache/demand/deploy owns the builder (container, Durable Object, secret).
// Reading it here fails the plan when it is missing.
const builder = cf.workers.getScript({ scriptName: "thorn-cache-builder" })

const worker = cf.workers.Script("cache", {
  name: "thorn-global-cache",
  code: thermite.asset("./worker.mjs"),
  compatibilityDate: "2026-01-01",
  bindings: {
    CACHE: { type: "r2_bucket", bucketName: bucket.name },
    BUILDS: { type: "service", service: builder.scriptName },
    LIMIT: { type: "ratelimit", namespaceId: "7301", simple: { limit: 600, period: 60 } },
  },
}, { adopt: "thorn-global-cache", protect: true })

cf.workers.Route("public", {
  zoneId: zone.id,
  pattern: "anoma.ly/thorn/cache/*",
  script: worker.name,
}, { protect: true })
