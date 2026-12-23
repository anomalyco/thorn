// This file and the statically linked modules run inside PsychoScript, with no OS API.
const modules = []
const packages = new Map()
const paths = new Map()
const instances = new Map()
const used = new Set()
const rules = []
const resolved = {}

function checkKeys(obj, allowed) {
  for (const key of Object.keys(obj)) {
    if (!allowed.includes(key)) throw new Error("unknown option: " + key)
  }
}

function declare(module, platform, spec) {
  const outputs = spec.outputs ?? ["out"]
  const pkg = {}
  for (const slot of outputs) {
    const ref = {
      path(suffix = "") {
        const token = { toString() { throw new Error("pass .path() directly through env or run") } }
        paths.set(token, { pkg, slot, suffix })
        return token
      },
    }
    pkg[slot] = ref
    if (slot === "out") pkg.path = ref.path
  }
  packages.set(pkg, { module, platform, spec, outputs })
  return pkg
}

function evaluate(id, platform, redirects, config) {
  // Config may contain functions or package references, which have no JSON identity.
  // Evaluate configured calls separately; equal build plans still share the store.
  const shared = config === undefined
  const cacheKey = JSON.stringify([id, platform, redirects.map(x => x.id)])
  if (shared && instances.has(cacheKey)) return instances.get(cacheKey)
  const mod = modules[id]
  if (mod.platforms.length && !mod.platforms.includes(platform)) {
    throw new Error((mod.name || "package") + " is only available for " + mod.platforms.join(", ") + ", not " + platform)
  }
  const thorn = {
    platform,
    version: mod.version || undefined,
    config: config ?? {},
    import(source, options = {}) {
      checkKeys(options, ["replace", "platform", "config", "source"])
      if (!mod.edges.has(source)) throw new Error("expected a static import: " + source)
      const child = options.platform ?? platform
      const nested = redirects.slice()
      const replacements = options.replace ?? {}
      for (const from of Object.keys(replacements)) {
        if (nested.some(rule => rule.from === from)) throw new Error("conflicting replacement: " + from)
        const target = replacements[from]
        if (typeof target === "string" && !mod.edges.has(target)) throw new Error("replacement must be a literal module address: " + target)
        const rule = { id: rules.length, from, target, owner: mod }
        rules.push(rule)
        nested.push(rule)
      }
      const match = redirects.find(rule => rule.from === source)
      let value
      if (match) {
        used.add(match.id)
        value = typeof match.target === "string" ?
          evaluate(match.owner.edges.get(match.target), child, nested, options.config) : match.target
      } else {
        value = evaluate(mod.edges.get(source), child, nested, options.config)
      }
      if (options.source === undefined) return value
      // A source override belongs to this import, never to a cached sibling.
      const base = packages.get(value)
      if (!base || base.spec.files) throw new Error("source override needs a build package")
      const override = declare(id, base.platform, { ...base.spec, source: options.source })
      packages.get(override).version = base.version
      return override
    },
    build(spec) {
      if (spec.vendor !== undefined) throw new Error("vendor was removed; fetch dependencies in a network: true step" + (mod.registry ? "; run `thorn registry update` to get current recipes" : ""))
      checkKeys(spec, ["version","name","outputs","source","tools","env","script","run","network","runsOn","sysroot","requires","hostLibs"])
      if ((spec.script !== undefined) === (spec.run !== undefined)) throw new Error("expected exactly one of script or run")
      if (spec.hostLibs !== undefined && (!Array.isArray(spec.hostLibs) || spec.hostLibs.some(lib => typeof lib !== "string"))) {
        throw new Error("hostLibs must be an array of library names")
      }
      if (spec.network !== undefined && typeof spec.network !== "boolean") throw new Error("expected network: true or false")
      return declare(id, platform, spec)
    },
    unpack(spec) {
      checkKeys(spec, ["name","version","archives","links","sysroot","requires","platform"])
      if (platform !== (spec.platform ?? "linux-amd64")) throw new Error("no archive for " + platform)
      return declare(id, platform, spec)
    },
    compose(files) {
      return declare(id, platform, { name: "layout", files })
    },
  }
  const value = mod.load(thorn)
  if (mod.requests.length) {
    const pkg = packages.get(value)
    if (!pkg) throw new Error("a published recipe must export a package")
    const version = pkg.spec.version ?? mod.version
    if (mod.version && version !== mod.version &&
        !(mod.version.split(".").length < 3 && version.startsWith(mod.version + "."))) {
      throw new Error(pkg.spec.name + "@" + mod.version + " does not match recipe version " + version)
    }
    if (version) for (const request of mod.requests) resolved[request] = version
    pkg.version = version
  }
  if (shared) instances.set(cacheKey, value)
  return value
}

// References are local to one action. Inserting an unrelated root cannot change a build key.
function finish(entry, platform) {
  const value = evaluate(entry, platform, [])
  for (const rule of rules) if (!used.has(rule.id)) throw new Error("unused replacement: " + rule.from)
  const roots = Array.isArray(value) ? value : [value]
  if (!roots.length) throw new Error("empty environment")
  const steps = []
  const seen = new Map()
  function visit(pkg) {
    if (seen.has(pkg)) {
      if (seen.get(pkg) < 0) throw new Error("cyclic build")
      return seen.get(pkg)
    }
    const def = packages.get(pkg)
    if (!def) throw new Error("expected a package returned by thorn.build or thorn.compose")
    seen.set(pkg, -1)
    const { spec, outputs, module, platform } = def
    const inputs = []
    function arg(value) {
      if (typeof value === "string") return { text: value }
      const ref = paths.get(value)
      if (!ref) throw new Error("expected string or .path()")
      const step = visit(ref.pkg)
      let index = inputs.findIndex(x => x.step === step && x.slot === ref.slot)
      if (index < 0) {
        index = inputs.length
        inputs.push({ step, slot: ref.slot })
      }
      return { input: index + 1, text: ref.suffix }
    }
    function entries(obj) {
      return Object.keys(obj).sort().map(name => ({ name, value: arg(obj[name]) }))
    }
    const tools = []
    const included = new Set()
    function addTool(tool) {
      if (included.has(tool)) return
      const dep = packages.get(tool)
      if (!dep) throw new Error("tools must contain packages only; use thorn.import()")
      included.add(tool)
      for (const requirement of dep.spec.requires ?? []) addTool(requirement)
      tools.push({ input: arg(tool.path()).input, sysroot: dep.spec.sysroot ?? false })
    }
    for (const tool of spec.tools ?? []) addTool(tool)
    // A build step gets its requires as inputs, a merged read-only $deps prefix,
    // and Linux store RPATH entries. Unpack and compose actions do not run a
    // sandbox job and keep their old shape.
    const deps = []
    if (spec.script !== undefined || spec.run !== undefined) {
      const seenDeps = new Set()
      function addRequirement(requirement) {
        const dep = packages.get(requirement)
        if (!dep) throw new Error("requires must contain packages only; use thorn.import()")
        if (seenDeps.has(requirement)) return
        seenDeps.add(requirement)
        const input = arg(requirement.path()).input
        if (!deps.includes(input)) deps.push(input)
        for (const child of dep.spec.requires ?? []) addRequirement(child)
      }
      for (const requirement of spec.requires ?? []) addRequirement(requirement)
    }
    // A composed layout copies files from packages that may themselves need
    // runtime libraries. Keep those libraries as direct inputs of the layout
    // so cache manifests can resolve the store references inside copied files.
    if (spec.files !== undefined) {
      const seenRuntime = new Set()
      function addRuntime(requirement) {
        const dep = packages.get(requirement)
        if (!dep) throw new Error("requires must contain packages only; use thorn.import()")
        if (seenRuntime.has(requirement)) return
        seenRuntime.add(requirement)
        arg(requirement.path())
        for (const child of dep.spec.requires ?? []) addRuntime(child)
      }
      for (const value of Object.values(spec.files)) {
        const ref = paths.get(value)
        if (!ref) continue
        const dep = packages.get(ref.pkg)
        if (!dep) continue
        for (const requirement of dep.spec.requires ?? []) addRuntime(requirement)
      }
    }
    const libraries = platform.startsWith("linux") ? deps : []
    const hostLibs = spec.hostLibs ?? []
    const env = entries(spec.env ?? {})
    const files = entries(spec.files ?? {})
    const argv = (spec.run ?? []).map(arg)
    let source = spec.source ?? {}
    if (typeof source === "string") {
      if (source === "." || source.startsWith("./")) source = { local: source }
      else if (source.startsWith("https://") && !source.includes(".git@")) source = { url: source }
      else source = { git: source }
    }
    checkKeys(source, ["url", "sha256", "local", "git", "checksums", "file", "strip"])
    if (source.file !== undefined && source.strip !== undefined) throw new Error("choose source.file or source.strip")
    const { checksums = "", ...material } = source
    const step = steps.length
    steps.push({ module, inputs, checksums, version: def.version ?? spec.version ?? "", action: {
      archives: spec.archives ?? [], links: entries(spec.links ?? {}),
      name: spec.name, platform, runsOn: spec.runsOn ?? platform, outputs, source: material,
      script: spec.script ?? "", argv, tools, env, files, network: spec.network ? "host" : "",
      ...(libraries.length ? { libraries } : {}),
      ...(hostLibs.length ? { hostLibs } : {}),
      ...(deps.length ? { deps } : {}),
    } })
    seen.set(pkg, step)
    return step
  }
  const selected = roots.map(visit)
  return { steps, roots: selected, resolved }
}
