# thorn

Thorn installs command-line tools for Linux (x86-64 and arm64), Apple Silicon (macOS 26+), and Windows x64 from JavaScript recipes. Each version lives in its own immutable directory. Try a tool without adding it to your PATH, or install it for your user.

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

See [the dogfood guide](DOGFOOD.md) for a first install, suggested packages and how to report problems. For native builds on a Mac, see [MACOS.md](MACOS.md). For building natively on Windows x64 from source (no published release downloads yet), see [WINDOWS.md](WINDOWS.md).

Linux builds need user namespaces and permission to create nested mounts. Restricted containers may block builds. The Linux executable is static; individual packages such as Node target glibc. The Mac executable uses Apple system libraries and the system sandbox; building from source needs Apple's Command Line Tools (`xcode-select --install`). Neither platform requires a package manager to run Thorn.

```sh
thorn run node@22.14.0 -- node --version
# v22.14.0
thorn run node@24.11.1 -- node --version
# v24.11.1
```

Upgrading from 0.1? Run `thorn update` and review the new lock. Recipe snapshots and cache records now use a portable archive format. Replace bootstrap strings like `"cc"` with package imports as shown below.


## Find a command

```sh
thorn                     # all commands
thorn help install        # usage and examples
thorn run --help          # same as thorn help run
thorn run node --help     # node's own help
thorn run node -- npx --help
```

In a terminal, `thorn plan` shows build order and `thorn versions node` groups releases by major. Use `thorn versions node --all` for every release; pipes get the full list, one release per line. Add `--json` to any command for its full result, or its error, as JSON on stdout. Progress goes to stderr; a warm `thorn run` stays quiet there when stderr is not a terminal, and `-q`/`--quiet` suppresses progress on any command. Set `NO_COLOR=1` for plain text or `THORN_VERBOSE=1` to keep each step in the log.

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

## Build an OCI image without Docker

On Linux x86-64, [bpack](https://github.com/anomalyco/bpack) can package a
static executable into an OCI archive inside Thorn's sandbox. From this checkout:

```sh
thorn registry update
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

Registry packages keep their metadata in `package.json`: `description`, `homepage`, SPDX `license`, `build` (`source`, `binary` or `bootstrap`) and an optional `platforms` array naming the target platforms that may evaluate the package, for example `["linux-amd64", "darwin-arm64"]`. Omitting `platforms` makes the package available on every platform; an empty array, non-string entries or unknown names are rejected. Building or planning for a platform outside the list fails before the package recipe evaluates. `thorn info` shows the list. A package can also carry a `delegate` object mapping version selectors to an upstream recipe, for example `{"*": "github.com/example/widget@tag:v{version}"}`. Matching versions build from that repository's recipe, pinned by the consuming project's lock, instead of local JavaScript files. Local recipes win over delegate rules of equal specificity, and more specific patterns win over `*`.

`upgrade` is manual. It uses [Anomaly Release](UPGRADE.md) for signed direct installations. If a package manager installed Thorn, use it to upgrade. Ordinary commands make no update checks.

## Clean up unused builds

```sh
thorn gc                    # preview only
thorn gc --apply            # remove the listed builds
```

Close running environments first. Thorn keeps the current and previous user profiles and every build they depend on. Project lockfiles record how to rebuild packages, not a request to retain them in the store. `gc` also removes runtimes unpacked by other Thorn versions and downloaded sources that no kept build names. It keeps source and fetch pins. Cached Git repositories and module trees are kept, because locked imports resolve from them offline.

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

The script runs inside Casket with a writable copy of `src`, an empty home, temporary storage and no network, not even the host's loopback. Only a [fetch step](#fetch-dependencies) gets the network. Only declared outputs survive. Interactive shells and `thorn run` have ordinary host access.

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
  requires: [greeting],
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

Use `thorn.import()` for local helpers, named packages and Git modules. The address must be a literal string, but the call can appear anywhere in a recipe: in conditionals, ternaries, arrays, object literals, functions and `thorn.build()` options. Imports are linked statically without evaluating branches that do not run; text inside template literal scripts and comments is ignored.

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

A published recipe can derive a registry import's version from the version being built, using `{version}`, `{major}`, `{minor}` or `{patch}`, with an optional integer offset. For example, a `rust` 1.100.1 recipe can write:

```js
const seed = thorn.import("rust-bootstrap@{major}.{minor-1}")
```

That resolves `rust-bootstrap@1.99` to the newest 1.99.x release and records the substituted address in `thorn.lock`. Placeholders require the importing recipe to have a selected version and only apply to named package imports; Git and relative addresses reject them. Negative or missing version components and malformed placeholders are errors.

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

The digest verifies the cache bytes. It doesn't authenticate the publisher. Each record only has to match the build key it claims, and Thorn reuses it for every later build with that key, so an index can replace the build of any package it names, including registry packages such as the compiler. Restored records aren't marked as imported. Only restore indexes from publishers you trust as much as the registry. Cache v3 uses canonical build paths, so compatible machines can restore under different user directories. It verifies the dependency closure, materializes local references and rejects unsupported embedded paths. Generate a new cache when migrating from older formats. The index includes build dependencies conservatively, but new indexes record each record's runtime references so restore materializes only the selected roots and those records, skipping build-only tools such as compilers. Older indexes still restore every record. For registry builds, Thorn automatically checks the [signed global cache](cache/README.md) after a local miss and falls back to building. An entry that fails its signature or digest checks is reported and ignored. Set `THORN_CACHE=0` to skip it or `THORN_OFFLINE=1` to disable downloads.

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

A build step's `requires` also become inputs of that step, merged into a read-only prefix available as `$deps` on Linux and macOS. The prefix is a symlink tree of their `include/`, `lib/`, `share/`, `lib/pkgconfig/`, `bin/` and other output trees. On Linux, `lib/x86_64-linux-gnu/` and `lib64/` are also exposed under `$deps/lib`, so the same script works on both platforms:

```sh
./configure --prefix="$out" --with-openssl="$deps"
cc -I"$deps/include" -L"$deps/lib" -o app app.c
```

Thorn never injects compiler or package-discovery variables. Scripts opt in from `$deps`; set `CPPFLAGS`, `LDFLAGS`, `PKG_CONFIG_PATH` or `CMAKE_PREFIX_PATH` in the recipe when a build needs them. `deps` is reserved and `$deps` is set only when the step has `requires`.

Every build step is audited before its output can be sealed or cached. On Linux, ELF executables and shared libraries must use Thorn's dynamic loader, require glibc 2.36 or older, and link only the standard C runtime libraries, libraries present in the step's `requires` outputs, or host hardware, display and audio driver SONAMEs listed in `hostLibs` (for example `libvulkan.so.1`, `libGL.so.1`, `libX11.so.6`, `libasound.so.2` or `libpulse.so.0`). `hostLibs` rejects anything outside that fixed driver allowlist; package every other dependency in Thorn and add it to `requires`. On macOS, Mach-O outputs may only link Apple system libraries and frameworks, or dylibs resolved inside the package output; host package manager install names such as `/usr/local/lib`, `/opt/homebrew/lib` and `/opt/local/lib` are rejected.

Script steps also get a POSIX `stage_install` helper:

```sh
stage_install /usr/local make install
```

It runs the command with `DESTDIR="$out"`, moves everything under `$out/usr/local` (including dotfiles, merging into existing directories) into `$out/`, and removes the empty staging prefix directories. Use it instead of `mv "$out/usr/local"/* "$out/"`, which misses dotfiles and leaves `$out/usr` behind.

- `source: "."` snapshots the recipe directory. A Git address as a source fetches files without adopting the upstream recipe. HTTPS sources strip one top-level directory by default. Set `strip: 0` for a flat tar or ZIP archive, or `file: "tool"` for a standalone file. Specify `{ url, sha256 }` to verify the first download. Otherwise `thorn lock` can record a first-use digest.
- Linux schedules up to four independent steps at once and tells build tools how many cores to use. Set `THORN_CORES` to a value from `1` to `16`; use `1` to run serially. Scripts see `THORN_CORES`, `MAKEFLAGS=-j<N>`, `CARGO_BUILD_JOBS=N`, `GOMAXPROCS=N` and `CMAKE_BUILD_PARALLEL_LEVEL=N` unless the recipe sets the variable itself; these values don't change a step's build key.
- `THORN_HOME` selects the store (default `~/.local/share/thorn`). `THORN_REGISTRY` selects another registry checkout. `THORN_OFFLINE=1` requires all inputs to be cached.
- Only use trusted recipes. The sandbox isolates build inputs; it isn't a boundary for hostile programs. On Linux a PID namespace stops every process when the build ends. macOS has none: a process that leaves the build's process group, such as a daemon or `setsid` child, keeps running after the build. See [MACOS.md](MACOS.md#recipe-portability).

## Fetch dependencies

Build steps run offline. To use a language's package manager, split the build in two. A `network: true` step runs the package manager's own fetch command and saves what it downloaded. The build step takes that output as an input and runs offline as usual.

```js
const rust = thorn.import("rust")
const version = "15.1.0"
const source = { url: `https://github.com/BurntSushi/ripgrep/archive/refs/tags/${version}.tar.gz` }

const deps = thorn.build({
  name: "ripgrep-deps", version, source, tools: [rust], network: true,
  script: `cargo vendor --locked "$out/vendor" | sed "s|$out/vendor|@vendor@|" > "$out/config.toml"`,
})

export default thorn.build({
  name: "ripgrep", version, source, tools: [rust], env: { DEPS: deps.path() },
  script: `
    mkdir -p .cargo
    sed "s|@vendor@|$DEPS/vendor|" "$DEPS/config.toml" > .cargo/config.toml
    cargo build --release --locked --offline
    install -Dm755 target/release/rg "$out/bin/rg"
  `,
})
```

A fetch step runs in the same sandbox with the host's network and Thorn's CA certificates in `$SSL_CERT_FILE`. On Linux the certificates are also at `/etc/ssl/certs/ca-certificates.crt`, beside the host's `/etc/resolv.conf` and `/etc/hosts`. On macOS the step may use the system resolver. Only a `script` or `run` step can set `network`.

- The build step sees the fetched files read-only at their store path. Don't record `$out` in the fetched files; write a placeholder and substitute `$DEPS` in the build step, as above. On macOS `$out` is a temporary path and an output that mentions it fails.
- The step's build key covers its action, source and inputs like any other step. Once its output is in the store or a cache, Thorn reuses it without fetching. `THORN_OFFLINE=1` fails a fetch step that would have to run.
- Fetch steps are ordinary packages: they can be packed, restored and served by the global cache, and building one directly shows what it fetched.
- Package managers run install scripts with the network during the fetch. Prefer skipping them there (`--ignore-scripts`) and run builds in the offline step.
- Give a fetch step only the source it needs. Its build key and pin change with its source, so a fetch from `source: "."` runs again after every edit.

Other ecosystems follow the same shape:

| Fetch step | Build step |
| --- | --- |
| `GOMODCACHE="$out" GOFLAGS=-modcacherw go mod download` | `GOMODCACHE="$DEPS" GOPROXY=off go build` |
| `npm ci --ignore-scripts && mv node_modules "$out/"` | `cp -R "$DEPS/node_modules" . && chmod -R u+w node_modules` |
| `bun install --frozen-lockfile --ignore-scripts`, then copy each `node_modules` | copy them back, then `bun run build` |

### Pin fetched dependencies

A fetch can change under the same inputs: an upstream registry may serve different files, or the fetch may not be reproducible. Thorn records what each fetch produced and fails when a later fetch differs:

```
fetch output differs from thorn.lock (the fetch isn't reproducible, or upstream changed)
```

`thorn lock` runs the project's fetch steps for this platform, building their tools if needed, and records each output's canonical digest in the `fetches` section of `thorn.lock`. An entry's key is `<name>@<version> <platform> <hash>`. The hash covers the step's action (script, source, environment and platform) and the digest of a local or Git source. It leaves out the digests of tools and other inputs, so machines whose tool builds differ in some bytes agree on the key. `thorn update` accepts new outputs; `thorn update --only ripgrep-deps` accepts one. Lock entries for another platform stay while that platform's plan still has the step; lock on that platform to add them. A lock without an entry for a fetch warns and falls back to the machine's pin.

Without a project lock, for example in `thorn install`, a machine pins the first output it fetched for each key under `$THORN_HOME/sources/fetch-*.pin`. Remove the named file to accept a new output.

## Working on Thorn

[Blood](src) links the modules, evaluates them through PsychoScript and schedules Casket actions. The [library](src/api.blood) owns resolution, builds, cache and profiles. The [CLI](cli) handles arguments, environment defaults, terminal output and launching interactive commands. [Native bindings](native) handle filesystem operations, HTTPS, Git and archive codecs. Building requires the Blood release that [project.js](project.js) selects and `thorn.lock` pins. `build.sh` gets it from an installed Thorn (`thorn build` in this checkout, which needs `gh` with access to Blood's releases), or set `BLOOD` to that release. It also needs Clang/LLD, CMake, Ninja, Git, bsdtar, GNU tar, curl and a sibling `thorn-packages` checkout with generated indexes.

PsychoScript fetches its pinned regex package at build time. Set `BLOOD_REPO` to a local checkout to build without fetching it.

```sh
./build.sh
tests/all.sh            # offline tests
tests/all.sh --network  # also download packages and use the production cache
```

Offline on Linux: `tests/cli.sh`, `catalog.sh`, `discover.sh`, `registry.sh`, `releases.sh`, `private.sh`, `profile.sh`, `sysroot.sh`, `deps.sh`, `stage-install.sh`, `relocation.sh`, `scheduler.sh`, `cores.sh`, `gc.sh`, `rpath.sh`, `audit-libs.sh`, `launch.sh`, `lock.sh`, `fetch.sh` (network steps against a loopback server, lock and machine pins), `import-version.sh`, `imports.sh`, `archive.sh`, `library.sh` (also builds the [embedding example](LIBRARY.md)), `upgrade.sh` and `cache-trust.sh` (both relink an isolated copy against a loopback HTTPS origin and disposable keys), and `node --test tests/global-cache.mjs tests/demand.mjs` for the cache Workers. Networked: `./smoke.sh`, `tests/portable.sh`, `bun.sh` and `go.sh` (fetch steps against the npm registry and the Go module proxy), `acceptance.sh` (fast cross-compilation and package checks) and `global-cache.sh`, which needs live production records and skips when they haven't been published for the current build keys. `tests/slow-acceptance.sh` is an opt-in full source-build acceptance test that runs `environment.sh`, the Node source builds and source-built Go cross-compilation; `tests/all.sh --network` does not run it. On macOS, `tests/all.sh` runs `macos.sh`, `profile.sh`, `deps.sh`, `stage-install.sh` and `audit-libs.sh`, plus `macos-tools.sh` with `--network`. Tests ignore inherited `THORN_*` settings ([tests/lib.sh](tests/lib.sh)); a platform-specific test exits 77 when skipped.

The [five-tool environment](examples/project.js) exercises Git, Python, Node, PostgreSQL and ripgrep, and `tests/slow-acceptance.sh` verifies it. The routine tests cover scoped overrides, Git locking, using a cached build offline, real shared libraries and cross-compilation. See [Releasing](RELEASING.md) for the local build and publication process.
