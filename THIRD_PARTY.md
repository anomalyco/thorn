# Third-party notices

## Linux runtime

Thorn statically links [Casket](https://github.com/anomalyco/casket), [libarchive](https://www.libarchive.org/), [libgit2](https://libgit2.org/), [curl](https://curl.se/), [OpenSSL](https://openssl-library.org/), zlib, liblzma, bzip2, zstd and the build toolchain's libc. The native versions and source URLs are recorded in [scripts/native](scripts/native) and [scripts/native.lock](scripts/native.lock). The private Blood compiler and standard store are build inputs only.

The embedded runtime archive includes the separate, unmodified Linux (x86-64 or arm64) executables for [GNU Bash](https://sources.debian.org/src/bash/) (GPL-3.0-or-later) and [BusyBox](https://sources.debian.org/src/busybox/) (GPL-2.0-only), plus the [Debian Mozilla CA certificate bundle](https://sources.debian.org/src/ca-certificates/). These are extracted to the user's data directory. See `licenses/` there for the Debian copyright notices. Archive filenames and SHA-256 hashes are in `scripts/native.lock`.

## Apple Silicon runtime

The Mac build uses the same statically linked Casket, libarchive, curl and libgit2, with Homebrew's OpenSSL, xz and zstd. Their versions are pinned in `scripts/native.lock` and recorded in each release's `thorn-macos-arm64.build`. It calls Apple system utilities instead of distributing Linux Bash and BusyBox. See `scripts/macos` for included notices.

## Windows x64 runtime

The Windows build statically links Casket, libarchive, curl (Schannel), libgit2 (WinHTTP), zlib, bzip2, xz (liblzma), zstd and the MSVC static C runtime, and uses Windows BCrypt (CNG) for SHA-256 instead of OpenSSL. It embeds the Debian Mozilla CA certificate bundle and a CRT-free command shim rather than Linux Bash and BusyBox. Source URLs and SHA-256 hashes are pinned in [scripts/native-windows.lock](scripts/native-windows.lock), and license notices are copied into the extracted runtime's `licenses/` directory.

## Blood and PsychoScript

The following MIT notice applies to Blood runtime and PsychoScript code:

MIT License

Copyright (c) 2026 Anomaly

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
