// The durable row is both a queue entry and the single-flight guard. Keep it
// through container startup, compilation, publication and retry delays.
export async function enqueue(db, key, now = Date.now()) {
  return db.transaction(async tx => {
    const current = await tx.get(key)
    if (current && (!current.cooldown || current.due > now)) return false
    await tx.put(key, { due: now, failures: 0 })
    const next = await tx.getAlarm()
    if (!next || next > now + 10_000) await tx.setAlarm(now)
    return true
  })
}

export async function drainOne(db, run, now = Date.now()) {
  // Durable Objects run at most one alarm handler at a time. Persist the next
  // wakeup before doing network I/O in case a deployment interrupts the job.
  const queue = [...await db.list()].filter(([, job]) => !job.cooldown)
  queue.sort((a, b) => a[1].due - b[1].due)
  if (!queue.length) return
  const [key, job] = queue[0]
  if (job.due > now) return db.setAlarm(job.due)
  await db.setAlarm(now + 15 * 60_000)
  try {
    await run(key, job.failures + 1)
    await db.delete(key)
  } catch (error) {
    job.failures++
    job.cooldown = job.failures >= 3
    job.due = Date.now() + (job.cooldown ? 3600 : 30 * 2 ** job.failures) * 1000
    await db.put(key, job)
    console.error("build failed", key, job.failures, error.message)
  } finally {
    // Cloudflare releases the single VM slot asynchronously after destroy.
    await db.setAlarm(Date.now() + 10_000)
  }
}
