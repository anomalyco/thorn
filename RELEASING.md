# Releasing Thorn

Thorn is built locally with the Blood release pinned in `thorn.lock`: Linux x86-64 on a Linux host, Apple Silicon on a Mac. Never upload the compiler, its standard store, caches or local workspaces. CI only checks maintainer scripts and syntax, publishes the signed manifest and copies the prebuilt npm tarball.

## Build

1. Set `VERSION`, commit it on `dev` and tag that commit: `git tag vVERSION`. Use a trusted sibling `thorn-packages` checkout (or `THORN_REGISTRY`) with `./registry index` run with Node 22.18+ and everything committed. `build.sh` refuses any Blood other than the locked release and records the registry as `dirty` unless its tree is clean.
2. Run `./build.sh && ./smoke.sh && tests/releases.sh && tests/profile.sh && tests/portable.sh && tests/acceptance.sh && tests/slow-acceptance.sh && tests/upgrade.sh`. `build.sh` writes `bin/thorn.build`: the binary's SHA-256, the Thorn commit (with `-dirty` for local changes), the registry revision, the Blood version, the native library stamp and, on a Mac, the Homebrew OpenSSL, xz and zstd versions. The commit is also embedded in the binary.
3. On the Mac, check out the same tag and registry revision, install the Homebrew versions pinned in `scripts/native.lock` and run `./build.sh` ([MACOS.md](MACOS.md)), or link IR from `./build.sh --emit-macos-ir`; the Mac link refuses IR generated from another commit. Run the Mac checks, then copy `bin/thorn` and `bin/thorn.build` to the Linux host as `<file>` and `<file>.build`.
4. On Linux, with npm, makepkg, Ruby and binutils available, run:

   ```sh
   THORN_MAC_BINARY=<file> THORN_RELEASE_KEY=<key> [THORN_CHANNEL=dev] scripts/release
   ```

   It refuses a dirty tree, a dirty registry, a `HEAD` that isn't `vVERSION`, and any binary whose `.build` record or embedded commit doesn't match `HEAD`, the registry revision and the locked Blood release. It writes `dist/VERSION/` from scratch and tests the Linux tarball and npm tarball from isolated installs. The release key is the Ed25519 key whose public half is in `src/upgrade.blood` and `.github/workflows/publish.yml`; keep it outside the repository. It is separate from the cache signing key.
5. Inspect `dist/VERSION/SHA256SUMS` and the archives. Use `readelf -l bin/thorn` and `readelf -d bin/thorn` to confirm there is no ELF interpreter or shared library. Test a clean Ubuntu x86-64 install and the Arch package.

## Publish

1. Push the tag and create the `vVERSION` GitHub release from it. Upload every file in `dist/VERSION/`. That is exactly `SHA256SUMS` and the files it lists; never edit it or add files by hand.
2. Dispatch `.github/workflows/publish.yml` from `dev` with the version, the reviewed SHA-256 of `SHA256SUMS` and the channel given to `scripts/release`. It verifies the hashes and signatures and publishes through Anomaly Release with GitHub OIDC, running the Anomaly Release client pinned by SHA-256. It never receives the signing key. A version is signed for one channel: to promote a dev build, release a new version on stable.
3. Mirror `dist/VERSION/thorn.rb` to `anomalyco/homebrew-tap` and `PKGBUILD` plus `thorn-bin.SRCINFO` (as `.SRCINFO`) to the `thorn-bin` AUR repository. Test the installed executable, a version listing and a sandboxed build on Arch.
4. Dispatch `.github/workflows/release.yml` from `dev` with the version and the SHA-256 of `anomaly-thorn-VERSION.tgz`. It publishes that tarball with npm trusted publishing (`@anomaly/thorn`, workflow `release.yml`, environment `release`, restricted to `dev`) and without a provenance attestation, because the tarball isn't built in CI. The first npm publication needs an authenticated scope owner.
5. Test the direct installer in an empty home (`https://github.com/anomalyco/thorn/releases/latest/download/install.sh`) and run `thorn upgrade`.
6. Recatalog and redeploy the on-demand cache builder with the new release and registry revision (`cache/README.md`, "Deploy the internal builder").

Never republish a version or move an existing tag.

## Signatures

`scripts/release` signs each executable's SHA-256 as `anomaly.thorn.<channel>.<os>-artifact.v2\n<version>\n<sha256>\n` into `thorn-<platform>.v2.sig`, published as the `<platform>-sig-v2` target. For stable it also signs the older `anomaly.thorn.<os>-artifact.v1\n<sha256>\n` into `thorn-<platform>.sig` (`<platform>-sig`), which clients before 0.3.5 check; that format has no channel or version, so dev builds never get one. `<os>` is `linux` or `macos`; each signature is 64 raw bytes.

## Trust roots

All HTTPS uses the Mozilla roots from the Debian `ca-certificates` package pinned in `scripts/native.lock`, embedded in the binary, plus the system's `/etc/ssl/certs` where it exists. Update that pin to the newest Debian stable package before each release. Root removals only reach users through a new release, and if Anomaly or GitHub moved to a root missing from both stores, `thorn upgrade` would fail; the fallback is to rerun the direct installer or reinstall with the package manager.
