# Building Thorn on Apple silicon

Use an arm64 shell, Xcode Command Line Tools (Apple clang, Python 3, Git),
and `brew install cmake openssl@3 xz zstd`. Put Homebrew on `PATH`. Use a
trusted `thorn-packages` checkout with `./registry index` already run; set
`THORN_REGISTRY` to its absolute path if it isn't next to Thorn.

With Blood 0.0.2 and its `std-store` installed on the Mac, run `./build.sh`.
Alternatively, generate LLVM IR on a Linux x86-64 development machine with
the same source and toolchain:

```sh
# Linux, in Thorn
./build.sh --emit-macos-ir .cache/mac-ir
tar -C .cache -czf .cache/mac-ir.tgz mac-ir

# Mac, in the matching Thorn checkout, after copying mac-ir.tgz into .cache/
tar -C .cache -xzf .cache/mac-ir.tgz
THORN_MACOS_IR="$PWD/.cache/mac-ir" ./build.sh
```

Only use IR you generated or trust. The build executes Blood's generated
`bootstrap.sh` and writes objects in that directory. Both paths compile
and link on the Mac. Don't share native build caches across hosts.

`bin/thorn` is a Mach-O executable. The build links libarchive, curl,
libgit2, OpenSSL, xz and zstd statically and checks that dynamic dependencies
are Apple system libraries or frameworks. Build on the oldest OS you need
to support and test there: Homebrew archives can require the build host's OS.
The Linux installation and upgrade artifacts are not macOS binaries.

## Checks

```sh
./tests/macos.sh
./tests/profile.sh
```

The first test copies the executable into an empty project, checks its
architecture and libraries, and exercises the embedded registry, a sandboxed
build, and cache export and restore without network access. The second uses
a local registry to exercise installation, replacement and rollback.

For an optional networked check, run `./tests/macos-tools.sh` with an
absolute `THORN_REGISTRY` path or a compatible embedded registry. It uses
the normal Thorn store, downloads prebuilt Go and Node 22 if needed, then
builds a pure Go program and generates a file with Node offline.

## Recipe portability

Darwin's Casket backend uses the system sandbox, not Linux mount namespaces.
It supplies private writable paths, so recipes must use `$out`, `$HOME` and
`$TMPDIR`. The runtime's `bin` contains links to selected macOS tools
(listed in `scripts/macos`), including Apple Bash and BSD utilities. The
runner must grant Casket read access to those individual executables.
Avoid embedding absolute store or staging paths in outputs: Darwin doesn't
mount the Linux `store_prefix()`, and the cache relocator only recognizes
that prefix. Use relative links and compiler path trimming where possible.

Linux sysroots, GNU-specific options and fixed Linux paths are not portable.
A successful host build does not imply that every registry recipe supports
the Mac.
