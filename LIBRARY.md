# Embed Thorn in a Blood application

The [`thorn` package](src/api.blood) owns package operations. The [CLI](cli)
is one consumer. Your program can use the same engine without a Thorn executable,
a shell command, or a parser for CLI output.

## Build the example

Use the [maintainer build dependencies](README.md#working-on-thorn), including
the Blood release pinned in `thorn.lock` and access to the pinned regex source. From the Thorn checkout:

```sh
mkdir -p .cache
work=$(mktemp -d "$PWD/.cache/consumer.XXXXXXXX")
cp -R examples/embed/{app,workspace.blood} "$work/"
./build.sh --library "$work/thorn"
cd "$work"
./thorn/build-app demo.main demo
env -i PATH=/empty ./demo "$PWD/data"
```

This compiles the app, Thorn and its dependencies together. The local SDK
contains Blood packages, native objects, the embedded registry and runtime,
and a link driver. There's no CLI entry point or CLI adapter in it. Distribute
the application with the applicable [third-party notices](THIRD_PARTY.md), not the SDK.

To use your own workspace, include `thorn/src`, `thorn/psychoscript` and
`thorn/pkg/*` as members; declare the `thorn` dependency with the capabilities
in [the example manifest](examples/embed/app/package.blood). Build on the
target platform. The Mac link step also uses the installed Homebrew libraries
listed in [MACOS.md](MACOS.md).

## Host contract

[The example](examples/embed/app/main.blood) is a complete program. Its
application logic looks like this:

```blood
let engine = thorn.open(thorn.Options {
    home: "$dir/store", bin: "$dir/bin",
})?
let target = thorn.Target { packages: ["hello"], directory: dir.clone() }
let plan = engine.plan(target)?
let build = engine.build(target)?
let changes = engine.install(target.packages)?
let env = engine.environment(target)?
let child = env.run(["hello"])?
```

- Provide `thorn.Native`, `std.mem.Arena` and `thorn.Silent` in the entry
  point. Functions using the engine declare `needs { thorn.Machine } fails
  { thorn.Problem }`. To receive progress, replace `thorn.Silent` with your
  own `thorn.Events` layer. See [the independent host test](tests/embedding/main.blood).
- Call `if thorn.helper() is .Some { value } { return value }` before app
  initialization. Casket starts a fresh copy of the host to enter the sandbox.
  On Linux and macOS only this child redirects its streams to the build log.
  On Windows the helper starts inside an AppContainer and inherits the caller's
  standard handles, so Thorn temporarily redirects `STD_OUTPUT_HANDLE` and
  `STD_ERROR_HANDLE` to `build.log` during each serial build step. A host that cannot
  re-enter its main function can set `Options.helper` to the absolute path
  of a dedicated executable implementing the same hook.
- `home` is an absolute data directory. `bin` is required only for profile
  changes. Use a consistent `bin` for each store. `registry` selects a local
  checkout; otherwise `refresh()` fetches `registry_url` and the embedded
  snapshot works before the first refresh. `mirrors`, `github_repo`, `offline`
  and `cache` are explicit options. Only the CLI interprets `THORN_*`.
- `thorn.open` is the only way to make an `Engine`; it checks every option.
- Each build step's outputs targeting the host platform are audited before the record is sealed or cached (cross-compiled steps are skipped). Linux ELF outputs may link only the standard C runtime ABI, libraries from the step's `requires` outputs, or the hardware, display and audio driver SONAMEs in the recipe's `hostLibs`; macOS outputs may link only Apple system libraries and files inside their own output. An offending build fails with a `BuildFailed` problem.
- `Target` accepts package names or a recipe path. `platform` is empty for
  `thorn.host_platform()` or one of `thorn.platforms()`; `environment` only
  accepts the host platform. `directory` defaults to the current directory; it selects the lockfile location for named requests
  and resolves relative recipe paths. For file targets, the lock lives beside
  the recipe. An empty target discovers `project.js`, `thorn.js` or `package.js`.
  `install` resolves package names independently of the current project's lock.
- An engine is a configuration handle. Each operation acquires and releases
  the store lock, including on errors. `search`, `info`, `versions`, `list`
  and a `gc` preview share it; other operations hold it exclusively. A call
  that has to wait emits `Phase.Waiting` first. Don't call back into the same store from
  a progress handler. Use `lock` to pin inputs across operations; a `Plan` is
  an inspection result, not an executable snapshot.
- The default is serial, with the caller owning signal handling. Linux
  `cores > 1` is for single-threaded hosts: steps build in forked workers.
  Events always reach your `thorn.Events` layer in the calling process; a
  worker's events arrive when that step finishes. Darwin and Windows always
  schedule serially. The CLI opts into signal cancellation and parallelism explicitly.
- `Progress` carries facts, not display instructions: a phase, the step's
  name, version and store key, its position in the plan, and a `message` for
  `Miss` and `Warning`. A `Build` lasts until the next event.

## Operations

| Call | Result |
| --- | --- |
| `search(term)`, `info(address)`, `versions(name)` | Listings, selected recipe or delegation, releases and aliases |
| `refresh()` | Registry commit |
| `plan(target)`, `plan.why(name)` | Typed steps and roots, paths to a dependency; fetches the plan's Git sources into the store |
| `build(target)` | All named outputs, one primary output per root, built and reused counts |
| `environment(target)` | Build and ordered executable directories, including runtime tools |
| `launch(target, command)` | Prepare a run command for a host to spawn or replace itself with; named registry requests reuse a revision-keyed warm launch cache |
| `env.default_command(package)` | The command named like the package, or its only command |
| `install(names)`, `sync(target)`, `uninstall(names)` | Profile changes with previous and current selections |
| `list()` | Installed names, versions and output paths |
| `rollback()` | Restore the previous profile; the changes it made |
| `lock(target)`, `update(target, only)` | Lockfile path, change status and version changes; `""` updates all. Both run the plan's [fetch steps](README.md#pin-fetched-dependencies) to pin their outputs |
| `pack(directory, target)`, `restore(location, digest)` | Index digest and record counts |
| `gc(apply)` | Unused record IDs, then other reclaimable paths under `home`; `false` previews, `true` removes |

`info` reports the selected local recipe or the delegated upstream repository, and `platforms` lists any platforms a registry package restricts itself to (empty means all). A registry package declares delegation rules in the `delegate` object of its `package.json`; resolution reads that data without running registry scripts.

`Environment.run(args)` returns captured `std.sys.Output` including the
child's exit status, with only the prepared `PATH` in its environment.
Use `Environment.command(args)` to customize a `std.sys.Command` instead.
`Launch` carries the build result, directories and resolved command name for
hosts that spawn or replace themselves; pass an empty command to select the
default command of the first package. Interactive shell and process replacement
are CLI decisions.

A `thorn.Problem` contains a message, a `kind` (`Usage`, `NotFound`,
`NotInstalled`, `Offline`, `Unlocked`, `BuildFailed`, `Cancelled`,
`Integrity`, `Io` or `Other`), an optional `hint` and, when available, the
failing step, exit code and tail of the build log. Callers decide what to
display or retry from `kind`, never from the message text.
The optional `thorn.upgrade(offline, allow_downgrade)` operation requires `thorn.UpgradeSys`
and is specific to a receipted direct installation of the Thorn executable.
It never updates an ordinary embedding host.
