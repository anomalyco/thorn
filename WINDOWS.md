# Building Thorn on Windows x64

Thorn builds and runs natively on Windows 10/11 and Windows Server 2025
(x86-64-v3, NTFS) as `windows-amd64`, without WSL, a daemon, administrator
rights or Developer Mode. Releases publish `thorn-windows-x64.exe` (and
`thorn-<version>-windows-x64.zip`), or build from source using the steps below.

## Prerequisites

- Visual Studio 2022 (or Build Tools) with the x64 MSVC C++ toolchain and the
  Windows SDK
- LLVM (`clang`, `clang-cl`, `lld-link`, `llvm-lib`, `llvm-readobj`)
- CMake, Ninja, Git, and Windows' built-in `tar.exe` and `curl.exe`
- Windows PowerShell 5.1 or PowerShell 7+
- A trusted `thorn-packages` checkout with `./registry index` already run (set
  `THORN_REGISTRY` or pass `-Registry` if it is not next to Thorn)

## Build and test

`thorn.lock` currently pins Blood 0.0.19, which does not ship a native Windows
compiler archive. Generate the Windows LLVM IR on a Linux x86-64 (or macOS
arm64) host from the matching checkout, then compile and link on Windows:

```sh
# Linux or macOS, in Thorn
./build.sh --emit-windows-ir .cache/win-ir
tar -C .cache -czf .cache/win-ir.tar.gz win-ir
```

```powershell
# Windows, in an x64 VS Developer PowerShell inside the matching Thorn checkout
tar -xzf .cache\win-ir.tar.gz -C .cache
.\scripts\build-windows.ps1 -IrDirectory .cache\win-ir -Test
```

Once a matching Windows `blood.exe` is installed (for the release pinned in
`thorn.lock`), omit `-IrDirectory` and optionally pass `-Blood <path>` to emit
IR locally on Windows.

`scripts/build-windows.ps1` verifies `MANIFEST.txt` (entry, target and shard sizes),
downloads and SHA-256-verifies the pinned static libraries listed in
`scripts/native-windows.lock` (zlib, bzip2, xz, zstd, libarchive, curl,
libgit2 and the Debian Mozilla CA bundle), builds them with `clang-cl` and the
static CRT (`/MT`), embeds a deterministic runtime archive plus the CRT-free
command shim, and links `bin\thorn.exe` with `lld-link`. It verifies that
`bin\thorn.exe` imports only Windows system DLLs (required because Casket
copies the executable alone to launch its sandbox helper) and writes
`bin\thorn.build`.

TLS and hashing use Windows-native backends instead of OpenSSL: curl uses
Schannel with the embedded CA bundle (and best-effort revocation checking),
libgit2 uses WinHTTP with the Windows certificate store, and SHA-256 uses
BCrypt (CNG).

## Checks

Run the offline end-to-end suite directly against a built binary and fixture:

```powershell
.\tests\windows.ps1 -Thorn .\bin\thorn.exe -Fixture .\.cache\win-fixture.exe
```

It copies `thorn.exe` into an isolated temporary directory without modifying
the user profile or global `PATH`, and exercises `--version`, `--help`, the
embedded registry, `thorn.unpack` (including `links`), sandboxed Casket LPAC
`run` builds (source copy, `requires`/`deps`, multi-output, host environment
and loopback network isolation, build-log capture, output-path leak rejection),
`thorn.compose`, `thorn run` (including argument quoting, exit codes, `.cmd`
commands, and cwd-shadowing prevention), `thorn shell`, `pack`/`restore`,
warm launch caching, `install`, version switching, conflict checks, `rollback`,
`uninstall`, `lock`, `sync`, `gc`, and local Git `registry update`.

## Paths and user profiles

- Store directory: `%THORN_HOME%`, defaulting to `%LOCALAPPDATA%\thorn` (or
  `%USERPROFILE%\AppData\Local\thorn`).
- Installed commands: `%USERPROFILE%\.local\bin`. Add that directory to `PATH`
  to run installed tools directly.
- Profile outputs (`profile\outputs\<name>`) use NTFS directory junctions, and
  installed commands use standalone shims (a CRT-free `.exe` shim importing
  only `kernel32.dll` for `.exe`/`.com`, or a `.cmd` wrapper for `.cmd`/`.bat`)
  pointing through `profile\bin\<cmd>`. Neither requires Developer Mode or
  administrator privileges. Shims keep the target executable in its own
  directory for sibling DLL and data lookup, forward the raw command-line tail,
  and switch immediately on `install`, `sync` and `rollback`.
- `thorn shell` starts `cmd.exe` with `PROMPT=(thorn) $P$G` and the selected
  packages' `bin` directories on `PATH`.

## Recipe portability and current limits

- **Platform name:** `windows-amd64` (separate store policy `thorn:windows-v5`).
- **Direct `run` steps only:** `script` steps and `sysroot: true` layers are
  rejected on `windows-amd64`. Recipes must use `run: [tool.path("bin/tool.exe"), ...]`
  with native Windows executables, `thorn.unpack`, or `thorn.compose`.
- **Offline sandbox only:** `network: true` fetch steps are not supported on
  `windows-amd64`. Builds run serially inside Casket's Less Privileged
  AppContainer (LPAC) and a kill-on-close Job Object with staged copies, no
  network capabilities, and explicit `USERPROFILE`, `LOCALAPPDATA`, `APPDATA`,
  `TEMP`, `TMP` and `SystemRoot` variables. See Casket's `WINDOWS.md` for LPAC
  details (including local fixed NTFS volume requirements and rejection of
  reparse points inside inputs).
- **Archive `links`:** `thorn.unpack` copies `links` targets within the output
  instead of creating symlinks so Casket can consume the output without
  Developer Mode.
- **No store-path relocation or PE import audit yet:** outputs that embed their
  temporary `\roots\output_` or `\roots\deps` path are rejected, and
  `thorn pack` refuses records referencing the local store path. Store entries
  are not marked read-only on Windows, and PE DLL import auditing is not yet
  implemented (unlike Linux ELF and macOS Mach-O audits).
- **Build-log capture:** because Casket's Windows helper starts already inside
  the LPAC and inherits the caller's standard handles, Thorn temporarily swaps
  `STD_OUTPUT_HANDLE` and `STD_ERROR_HANDLE` to `build.log` for the duration
  of each `casket.run` call and restores them afterward.
- **Registry recipes:** a working `thorn.exe` does not mean every package in
  `thorn-packages` supports `windows-amd64`; Windows recipes and signed
  release artifacts are tracked separately.
