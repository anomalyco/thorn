# thorn

Thorn installs command-line tools for Linux x86-64 and Apple Silicon (macOS 26+) from JavaScript recipes. Each version lives in its own immutable directory. Try a tool without adding it to your PATH, or install it for your user.

You can also [embed Thorn in a Blood application](LIBRARY.md). The CLI uses the same typed package API.

## Install

```sh
brew install anomalyco/tap/thorn
```

On Linux x64 you can also run `npm install -g @anomaly/thorn`.

Or use the direct installer. It checks the executable against the SHA-256 published with it, installs under `~/.local/share/thorn-cli` and adds a link in `~/.local/bin`.

```sh
curl -fsSL https://github.com/anomalyco/thorn/releases/latest/download/install.sh -o install-thorn.sh
bash install-thorn.sh
export PATH="$HOME/.local/bin:$PATH"
thorn --version
```

See [the dogfood guide](DOGFOOD.md) for a first install, suggested packages and how to report problems. For native builds on a Mac, see [MACOS.md](MACOS.md).

Linux builds need user namespaces and permission to create nested mounts. Restricted containers may block builds. The Linux executable is static; individual packages such as Node target glibc. The Mac executable uses Apple system libraries and the system sandbox. Neither platform requires a package manager to run Thorn.

```sh
thorn run node@22.14.0 -- node --version
# v22.14.0
thorn run node@24.11.1 -- node --version
# v24.11.1
```

Upgrading from 0.1? Run `thorn update` and review the new lock. Recipe snapshots and cache records now use a portable archive format. Replace bootstrap strings like `"cc"` with package imports as shown below.


### Bun workspaces

Use a pinned Bun tool with `vendor: { bun: [".", "packages/cli"] }` to select
workspace paths from a v1 text `bun.lock`. For a single package use `["."]`.
Thorn resolves the lock in an isolated step, downloads public npm tarballs
and verifies their SHA-512 integrity before populating `.thorn-bun` in the
build directory. In the recipe, run the matching install without network
access or lifecycle hooks:

```sh
export BUN_INSTALL_CACHE_DIR="$PWD/.thorn-bun"
export NODE_PATH="$PWD/node_modules"
bun install --frozen-lockfile --offline --ignore-scripts --filter ./ --filter ./packages/cli
```

The cache layout targets Bun 1.4.4. Selected Git dependencies and custom
registries are unsupported. See [OpenCode's recipe](https://github.com/anomalyco/opencode/blob/24e2cb9345effe0cb71c69c086aa822e055b6c66/thorn.js)
for the headless CLI build. A cold install needs space for the source tree,
dependency cache and compiler output.

## Find a command

```sh
thorn                     # all commands
thorn help install        # usage and examples
thorn run --help          # same as thorn help run
thorn run node --help     # node's own help
thorn run node -- npx --help
```

In a terminal, `thorn plan` shows build order and `thorn versions node` groups releases by major. Use `thorn versions node --all` for every release; pipes get the full list, one release per line. Add `--json` to any command for its full result, or its error, as JSON on stdout. Progress goes to stderr. Set `NO_COLOR=1` for plain text or `THORN_VERBOSE=1` to keep each step in the log.

Thorn exits with 0 on success, 1 when an operation fails, 2 for a usage error, 3 when a build fails and 130 when it was cancelled. `thorn run` exits with the command's own status.

## Try a tool without installing it globally

```sh
thorn search database
thorn info node@lts
thorn versions node
thorn shell node@22 ripgrep
```

Thorn reports what it downloads, builds or reuses. Long steps show elapsed time every 10 seconds. When the `(thorn)` prompt appears, try:

```sh
node --version
printf 'one\ntwo\n' | rg two
exit
```

`exit` restores your previous shell. Thorn keeps the built tools in its store so the next run can reuse them. `thorn run` takes the same package names and runs one command after `--`. Without `--`, `thorn run opencode --standalone` runs the package's own command, the one named like the package or its only command, and passes every later argument to it. Put Thorn's own flags before the package name. An argument is a recipe file only when it contains `/` or ends in `.js`.

- `node@22.14.0` asks for one exact release.
- `node@22` selects the latest stable release in the 22 line in the registry snapshot.
- `node@lts` follows the registry's LTS alias.
- `node` uses the default release.

The index helps with discovery. You can try an exact patch even if it isn't indexed. If it can't be built, Thorn won't substitute another patch.

## Install tools for your user

```sh
thorn install postgres node@25
node --version
psql --version
thorn list

thorn install node@lts   # switch the installed Node version
thorn uninstall postgres
```

Thorn links commands into `~/.local/bin`. Put that directory first on `PATH` to prefer them over system tools. `thorn list` shows the exact installed versions. Each package has one active version; use `thorn run` to try another without switching.

Installs ignore the current project's lock. Thorn builds the whole request before switching the profile and refuses to overwrite unrelated commands. Uninstalling removes the links and keeps the cached build.

## Install from a private GitHub repository

For a package delegated to a private GitHub commit, sign in with `gh` and select the one repository that Thorn may read:

```sh
THORN_GITHUB_REPO=example/tools thorn install example-tool
```

Thorn asks `gh` for the standalone root `thorn.js` at that commit and for checksum-pinned tagged source archives and release assets from the same repository. Use the same setting for subsequent lock or build commands. Other repositories still use the normal Git and HTTPS clients. Offline mode uses only local files.

### Build an OCI image without Docker

On Linux x86-64, [bpack](https://github.com/anomalyco/bpack) can package a
static executable into an OCI archive inside Thorn's sandbox. The tool builds
from source and needs private Blood access at build time. From this checkout:

```sh
thorn registry update
export THORN_GITHUB_REPO=anomalyco/blood-private
out=$(thorn build examples/bpack/package.js)
tar -tf "$out/image.tar"
```

The [example](examples/bpack/package.js) imports `bpack` as a build tool and
packages its own executable using a [scratch Dockerfile](examples/bpack/context/Dockerfile).

## Keep a user profile in Git

Put your everyday tools in `profile.js`:

```js
const node = thorn.import("node@lts")
const jq = thorn.import("jq")
const fzf = thorn.import("fzf")

export default [node, jq, fzf]
```

```sh
thorn lock profile.js
thorn sync profile.js
thorn list
thorn rollback
```

`sync` replaces the whole user profile with the locked selection. It removes links for omitted packages. A failed build or a conflicting command leaves the current profile active. `rollback` swaps the last two profiles without fetching or building anything.

## Update the right thing

```sh
thorn registry update       # download the latest recipe snapshot
thorn update profile.js --only node    # refresh the project's Node pin
thorn sync profile.js       # activate a locked user profile
thorn upgrade               # update Thorn itself on a supported direct install
```

The default [registry](https://github.com/anomalyco/thorn-packages) is a Git repository. Each binary includes a snapshot. `registry update` verifies and switches to a local copy of the latest Git tree. `THORN_REGISTRY_URL` selects a mirror. `THORN_REGISTRY` selects a checkout directly and takes precedence. Resolution uses local data and does not run the registry's discovery scripts.

`upgrade` is manual. It uses [Anomaly Release](UPGRADE.md) for signed direct installations. If a package manager installed Thorn, use it to upgrade. Ordinary commands make no update checks.

## Clean up unused builds

```sh
thorn gc                    # preview only
thorn gc --apply            # remove the listed builds
```

Close running environments first. Thorn keeps the current and previous user profiles and every build they depend on. Project lockfiles record how to rebuild packages, not a request to retain them in the store. `gc` also removes runtimes unpacked by other Thorn versions and downloaded sources that no kept build names. Cached Git repositories and module trees are kept, because locked imports resolve from them offline.

## Share a project

Create `project.js` in your project directory:

```js
const node = thorn.import("node@22")
const rg = thorn.import("ripgrep")

export default [node, rg]
```

```sh
thorn lock
git add project.js thorn.lock
thorn run -- node --version
thorn shell
```

The array chooses which packages contribute commands. The lock records the exact releases, recipe snapshots and source pins. Commit both files. Teammates and CI can run `thorn run -- node test.js` against that selection.

```sh
thorn update --only node
git diff thorn.lock
```

An update stays within the version you requested. To change major versions, edit `project.js` and run `thorn lock`. You can have both versions on the same machine, but two packages exposing the same command in one shell are an error.

## Build your first package

Start in a new directory so the previous `project.js` doesn't take precedence.

```sh
mkdir -p hello/src
cd hello
printf '#include <stdio.h>\nint main(void) { puts("hello"); }\n' > src/hello.c
```

Write `thorn.js`:

```js
const gcc = thorn.import("gcc")

export default thorn.build({
  name: "hello",
  source: "./src",
  tools: [gcc],
  script: `
    mkdir -p "$out/bin"
    cc hello.c -o "$out/bin/hello"
  `,
})
```

```sh
thorn plan
thorn build
thorn run -- hello
# hello
```

`tools` lists the programs the script needs while it runs. Here `gcc` makes a C compiler available on `PATH`. The finished `hello` does not need the compiler.

`thorn.build()` returns a description. `plan` shows the graph. `build` executes the work and prints the output path. Run it again and look for `cached`. Change `hello.c` and build again: you get a new path and the original stays intact.

The script runs inside Casket with a writable copy of `src`, an empty home, temporary storage and no network, not even the host's loopback. Only declared outputs survive. Interactive shells and `thorn run` have ordinary host access.

## Use another package's files

Say a library produces compiled code and development headers. Name the outputs yourself:

```js
// greeting.js
const gcc = thorn.import("gcc")

export default thorn.build({
  name: "greeting",
  source: "./lib",
  tools: [gcc],
  outputs: ["out", "dev"],
  script: `
    mkdir -p "$out/lib" "$dev/include"
    cc -shared -fPIC greeting.c -o "$out/lib/libgreeting.so"
    cp greeting.h "$dev/include/"
  `,
})
```

Import it in another recipe. `.path()` names a file or directory that may not exist yet. Thorn builds the library first and passes the resulting paths to the compiler.

```js
// binary.js
const gcc = thorn.import("gcc")
const greeting = thorn.import("./greeting.js")

export default thorn.build({
  name: "hello",
  source: "./app",
  tools: [gcc],
  env: {
    HEADERS: greeting.dev.path("include"),
    LIBS: greeting.path("lib"),
  },
  script: `
    mkdir -p "$out/bin"
    cc hello.c -I"$HEADERS" -L"$LIBS" -Wl,-rpath,'$ORIGIN/../lib' -lgreeting -o "$out/bin/hello"
  `,
})
```

The executable looks for its library relative to itself. `thorn.compose()` puts existing files into that layout without compiling anything:

```js
// thorn.js
const hello = thorn.import("./binary.js")
const greeting = thorn.import("./greeting.js")

export default thorn.compose({
  "bin/hello": hello.path("bin/hello"),
  "lib/libgreeting.so": greeting.path("lib/libgreeting.so"),
})
```

Try the complete example from a Thorn checkout:

```sh
thorn run examples/link/package.js -- hello
thorn why greeting examples/link/package.js
```

You can swap the library in the layout without recompiling the executable **if the replacement is compatible**. Thorn doesn't infer compatibility from filenames.

## Customize an import

Use `thorn.import()` for local helpers, named packages and Git modules. Write each import as a top-level `const` with a literal address.

```js
const custom = thorn.import("./filter.js", {
  config: { color: false },
})
```

Inside `filter.js`, use `const { color = true } = thorn.config`. Options are ordinary JavaScript values, local to the receiving module. Dependencies get their own defaults.

A named package selects software. A Git address selects a repository revision and loads its root `thorn.js`. These are different requests:

```js
const published = thorn.import("widget@2.1.0")
const upstream = thorn.import("github.com/example/widget@main")
const fork = thorn.import("widget@2.1.0", { source: "./my-checkout" })
```

Here `widget` is illustrative. `upstream` supplies its own recipe. `fork` keeps the published recipe but changes the source directory. A source override must match what that recipe expects. The Node recipes install upstream binary archives; they don't compile a Node checkout.

Change a dependency in just one branch of a graph:

```js
const postgres = thorn.import("./postgres.js")
const git = thorn.import("./git.js", {
  replace: { "./ssl.js": "./patched.js" },
})

export default [git, postgres]
```

The replacement reaches Git's imports before their JavaScript runs. Postgres still sees the original. See [the scoped example](examples/scoped/project.js). You can also pass a package value as a replacement.

## Cross-compile

```sh
thorn build examples/cross/package.js --platform linux-arm64
```

`thorn.platform` is what you're building **for**. `runsOn` is where the script executes. [The Go example](examples/cross/package.js) runs a generator on x86-64 and produces an ARM64 executable. Running that result needs an ARM-compatible machine or emulator.

## Share a binary cache

```sh
digest=$(thorn pack ./cache examples/project.js)
echo "$digest"
```

Move the cache and the project to another compatible machine. Get the index digest from a publisher you trust, then:

```sh
thorn restore ./cache "$digest"
THORN_OFFLINE=1 thorn run examples/project.js -- rg --version
```

The digest verifies the cache bytes. It doesn't authenticate the publisher. Each record only has to match the build key it claims, and Thorn reuses it for every later build with that key, so an index can replace the build of any package it names, including registry packages such as the compiler. Restored records aren't marked as imported. Only restore indexes from publishers you trust as much as the registry. Cache v3 uses canonical build paths, so compatible machines can restore under different user directories. It verifies the dependency closure, materializes local references and rejects unsupported embedded paths. Generate a new cache when migrating from older formats. It includes build dependencies conservatively. For registry builds, Thorn automatically checks the [signed global cache](cache/README.md) after a local miss and falls back to building. An entry that fails its signature or digest checks is reported and ignored. Set `THORN_CACHE=0` to skip it or `THORN_OFFLINE=1` to disable downloads.

## Build tools

```js
const gcc = thorn.import("gcc")
const make = thorn.import("make")

export default thorn.build({
  name: "example",
  source: "./src",
  tools: [gcc, make],
  script: `
    make
    make install PREFIX="$out"
  `,
})
```

`tools` takes packages. They are ordinary graph inputs: locking, replacement and cache identity work the same as for any other dependency. Scripts start with the bundled Bash and a small set of BusyBox commands. `run: [tool.path("bin/program"), "arg"]` runs a program directly without a shell.

Use `thorn info NAME` to see how the registry builds the selected package. Source recipes compile inside the sandbox; a cache hit reuses the result. Where offered, `NAME-bin` installs a pinned upstream distribution instead. The build label describes the package itself, not its entire dependency tree.

On Linux, Make builds itself with the upstream bootstrap script, and Go builds from source with an older Go compiler. The initial compiler, libc and utilities still come from pinned archives via `thorn.unpack()`. No host package manager is involved. Both `thorn.build()` and `thorn.unpack()` can expose a Linux tool as a `sysroot: true` layer under the sandbox's `/usr`. Its `requires` are included when another build uses it as a tool; `tools` are only used to build the package itself.

- `source: "."` snapshots the recipe directory. A Git address as a source fetches files without adopting the upstream recipe. HTTPS sources strip one top-level directory by default. Set `strip: 0` for a flat tar or ZIP archive, or `file: "tool"` for a standalone file. Specify `{ url, sha256 }` to verify the first download. Otherwise `thorn lock` can record a first-use digest.
- Linux schedules up to four independent steps at once. Set `THORN_JOBS` to a value from `1` to `16`; use `1` to run serially.
- `THORN_HOME` selects the store (default `~/.local/share/thorn`). `THORN_REGISTRY` selects another registry checkout. `THORN_OFFLINE=1` requires all inputs to be cached.
- Only use trusted recipes. The sandbox isolates build inputs; it isn't a boundary for hostile programs. On Linux a PID namespace stops every process when the build ends. macOS has none: a process that leaves the build's process group, such as a daemon or `setsid` child, keeps running after the build. See [MACOS.md](MACOS.md#recipe-portability).

## Working on Thorn

[Blood](src) links the modules, evaluates them through PsychoScript and schedules Casket actions. The [library](src/api.blood) owns resolution, builds, cache and profiles. The [CLI](cli) handles arguments, environment defaults, terminal output and launching interactive commands. [Native bindings](native) handle filesystem operations, HTTPS, Git and archive codecs. Building requires a private Blood 0.0.2 compiler with its standard store, Clang/LLD, CMake, Ninja, Git, bsdtar, GNU tar, curl and a sibling `thorn-packages` checkout with generated indexes. The public release contains the resulting executable, not the compiler.

PsychoScript resolves its pinned regex package at build time. Keep a sibling `blood-private` checkout, set `BLOOD_REPO` to a local checkout, or give Git read access to fetch the pinned revision. Running Thorn requires no repository access for this dependency.

```sh
./build.sh
tests/all.sh            # offline tests
tests/all.sh --network  # also download packages and use the production cache
```

Offline on Linux: `tests/cli.sh`, `catalog.sh`, `discover.sh`, `registry.sh`, `releases.sh`, `private.sh`, `profile.sh`, `sysroot.sh`, `relocation.sh`, `scheduler.sh`, `gc.sh`, `launch.sh`, `lock.sh`, `archive.sh`, `library.sh` (also builds the [embedding example](LIBRARY.md)), `upgrade.sh` and `cache-trust.sh` (both relink an isolated copy against a loopback HTTPS origin and disposable keys), and `node --test tests/global-cache.mjs tests/demand.mjs` for the cache Workers. Networked: `./smoke.sh`, `tests/portable.sh`, `bun.sh`, `acceptance.sh` (runs `environment.sh`) and `global-cache.sh`, which needs live production records. On macOS, `tests/all.sh` runs `macos.sh` and `profile.sh`, plus `macos-tools.sh` with `--network`. Tests ignore inherited `THORN_*` settings ([tests/lib.sh](tests/lib.sh)); a platform-specific test exits 77 when skipped.

The [five-tool environment](examples/project.js) exercises Git, Python, Node, PostgreSQL and ripgrep. The tests cover scoped overrides, Git locking, using a cached build offline, real shared libraries and cross-compilation. See [Releasing](RELEASING.md) for the local build and publication process.
