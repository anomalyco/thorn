# Building Thorn on Apple silicon

Use an arm64 shell, Xcode Command Line Tools (Apple clang, Python 3, Git),
and `brew install cmake openssl@3 xz zstd`. Put Homebrew on `PATH`. Use a
trusted `thorn-packages` checkout with `./registry index` already run; set
`THORN_REGISTRY` to its absolute path if it isn't next to Thorn.

With Thorn installed on the Mac (it builds the Blood release pinned in
`thorn.lock`) or `BLOOD` set to that release, run `./build.sh`.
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
build, a C and C++ build with the Command Line Tools and make, and cache
export and restore without network access. The second uses
a local registry to exercise installation, replacement and rollback.

For an optional networked check, run `./tests/macos-tools.sh` with an
absolute `THORN_REGISTRY` path or a compatible embedded registry. It uses
the normal Thorn store, downloads prebuilt Go and Node 22 if needed, then
builds a pure Go program and generates a file with Node offline.

## Recipe portability

Darwin's Casket backend uses the system sandbox, not Linux mount namespaces.
It supplies private writable paths, so recipes must use `$out`, `$HOME` and
`$TMPDIR`. The runtime's `bin` contains links to selected macOS tools
(listed in `scripts/macos`), including Apple Bash and BSD utilities, plus
`stage_install`. The runner must grant Casket read access to those individual
executables. Darwin doesn't mount the Linux `store_prefix()`: `$out` and the
sources are temporary host paths, and inputs are this machine's store paths. A
step's `requires` are assembled into a temporary read-only symlink tree granted
to Casket and exposed as `$deps`; an output that mentions that temporary
`$deps` path fails, as does one that mentions its temporary `$out`. The
cache relocator only recognizes the Linux prefix, and `thorn pack` refuses a
record that mentions the store. Use relative links and compiler path trimming.
Prefer `--with-foo="$deps"` and explicit `-I"$deps/include"` / `-L"$deps/lib"`
flags over host or temporary prefixes, and `stage_install /usr/local ...`
when an installer needs a staging prefix.

The macOS sandbox is weaker than Linux's:

- There is no PID namespace. Thorn stops the build's process group, but a
  process that calls `setsid` or daemonizes keeps running and can still
  write files it opened in the output. Verification later reports the change.
- The build key covers the runtime's links to `/bin` and `/usr/bin`, not the
  tools behind them, so an OS update alone doesn't change cache keys. A CLT
  update does (see above).
- A sandbox profile error is reported as an unsupported Darwin sandbox policy.

A fetch step (`network: true`) gets the network through the sandbox profile:
sockets, the system resolver (mDNSResponder) and the resolver and trust
configuration under `/etc` and `/var/run`. `$SSL_CERT_FILE` names Thorn's CA
bundle; there is no `/etc/ssl/certs` file on macOS. Every other step has no network.

## Apple's toolchain

Every Darwin `script` step (including fetch steps) gets Apple's standalone
Command Line Tools (CLT) read-only, without the network:
`/Library/Developer/CommandLineTools/usr/bin` comes after the recipe's tools
and before the runtime's OS tools on `PATH`, and `DEVELOPER_DIR` and
`SDKROOT` (`SDKs/MacOSX.sdk`) point into it. That provides `cc`, `c++`,
`clang`, `ld`, `ar`, `make` and `python3`, so a recipe can list only the tools
the CLT lacks. The runtime's `xcrun` resolves tools and the SDK in the CLT, so
its `gcc` and `g++` shims work too. Steps that run a program directly (`run`)
get neither the runtime's tools nor the CLT. Xcode.app, `xcodebuild`,
`pkgutil` and the other `/usr/bin` shims aren't available; install the
standalone tools with `xcode-select --install`. A build that needs them and
can't find them fails with that hint.

The build key of such a step includes the CLT's identity: the digest of the
installer's bill of materials for `com.apple.pkg.CLTools_Executables`, which
lists every file with its checksum, and the selected SDK's name and
`SystemVersion.plist`. Updating the CLT or switching its default SDK changes
those keys, so different toolchain versions never share cache records;
reinstalling the same version doesn't. Linux keys don't change.

Linux sysroots, GNU-specific options and fixed Linux paths are not portable.
A successful host build does not imply that every registry recipe supports
the Mac.
