# Releasing Thorn

Thorn follows the Abattoir release standard. Builds use the public Blood release pinned in `thorn.lock` (`blood-bin`, installed by Thorn itself). `.github/workflows/release.yml` runs unprivileged build, test, and packaging checks on every pull request and push to `dev`, and performs full signed releases on `workflow_dispatch` from `dev`.

## Release via GitHub Actions (default)

1. Ensure `anomalyco/thorn-packages` `dev` is up to date (with `./registry index` committed).
2. Dispatch `.github/workflows/release.yml` from `dev`:
   - `channel`: `dev` (Anomaly Release only, `0.0.0-dev-<run_number>`) or `stable` (bumps the latest `vX.Y.Z` tag by `bump`: `patch`, `minor`, or `major`).
   - `dry_run`: `true` (default) builds, tests, and packages without touching credentials; `false` signs and publishes.
   - Version numbers are computed from tags and stamped at build time (`THORN_VERSION`); CI never commits version bumps back to the repo.
3. Pipeline stages:
   - **Unprivileged build & package (`linux`, `linux-arm64`, `macos`, `windows`, `package`, `check`):** read-only contents, no `environment`, no secrets, no `id-token`. `linux` installs the pinned bootstrap Thorn binary, lets Thorn fetch `blood-bin@0.0.19`, builds and tests Thorn (`./build.sh`, `blood check`, `tests/all.sh`), and emits macOS and Windows LLVM IR. `linux-arm64` builds and tests a static AArch64 `bin/thorn` natively using the pinned `blood-0.0.19-linux-arm64.tar.gz` release. `macos` and `windows` link and test `bin/thorn` and `bin/thorn.exe` from the verified IR artifacts. `package` verifies all four binaries, builds the tarballs, Windows zip, npm tarball, `PKGBUILD`/`thorn-cli-bin.SRCINFO`, `thorn.rb`, and `install.sh`, and writes `SHA256SUMS`.
   - **Privileged signing & publishing (`environment: release`, restricted to `dev`):** sparse-checks out only `/.github/release/` at `github.sha`, verifies every artifact digest before acting, disables caches, and never executes downloaded binaries.
     - `sign` assumes AWS OIDC role `github/thorn-release` (`output-env-credentials: false`), reads `thorn/release/SIGNING_KEY` from AWS Secrets Manager via `with-secrets.sh`, and signs both binaries.
     - `publish` publishes to Anomaly Release via GitHub OIDC (`anoma.ly/release/client.sh`, pinned by SHA-256).
     - On `stable` only: `npm` publishes `@anomaly/thorn` with OIDC provenance; `homebrew-stage` → `homebrew` → `record-brew` verifies and pushes `thorn.rb` to `anomalyco/homebrew-tap`; `aur` pushes `thorn-cli-bin` to the AUR; and `github` creates tag `vVERSION` and the GitHub Release only after publishing succeeds.
4. Test the direct installer in an empty home (`https://github.com/anomalyco/thorn/releases/latest/download/install.sh`) and run `thorn upgrade`.
5. Recatalog and redeploy the on-demand cache builder with the new release and registry revision (`cache/README.md`, "Deploy the internal builder").

Keep GitHub repo and environment secrets empty; signing and mirror keys live in AWS Secrets Manager (`anomalyco/secrets`).

## Local fallback build & publish

You can still build and stage a release locally:

1. Set `VERSION`, commit it on `dev` and tag that commit: `git tag vVERSION`. Use a trusted sibling `thorn-packages` checkout (or `THORN_REGISTRY`) with `./registry index` run with Node 22.18+ and everything committed.
2. Run `./build.sh && tests/all.sh --network` on Linux x86-64.
3. On Apple Silicon, check out the same tag and registry revision, install the Homebrew versions in `scripts/native.lock`, and run `./build.sh` ([MACOS.md](MACOS.md)) or link IR from `./build.sh --emit-macos-ir`. Run `tests/macos.sh` and `tests/profile.sh`, then copy `bin/thorn` and `bin/thorn.build` to the Linux host as `<file>` and `<file>.build`.
4. On Linux, run:

   ```sh
   THORN_MAC_BINARY=<file> THORN_RELEASE_KEY=<key> [THORN_CHANNEL=dev] scripts/release
   ```

5. Push the tag, create the `vVERSION` GitHub Release with every file in `dist/VERSION/`, and dispatch `.github/workflows/publish.yml` from `dev` with the version, reviewed SHA-256 of `SHA256SUMS`, and channel.

Never republish a version or move an existing tag.

## Signatures

`sign.sh` / `scripts/release` sign each executable's SHA-256 as `anomaly.thorn.<channel>.<os>-artifact.v2\n<version>\n<sha256>\n` into `thorn-<platform>.v2.sig`, published as the `<platform>-sig-v2` target. For stable it also signs the older `anomaly.thorn.<os>-artifact.v1\n<sha256>\n` into `thorn-<platform>.sig` (`<platform>-sig`), which clients before 0.3.5 check; that format has no channel or version, so dev builds never get one. `<os>` is `linux` or `macos`; each signature is 64 raw bytes.

## Trust roots

All HTTPS uses the Mozilla roots from the Debian `ca-certificates` package pinned in `scripts/native.lock`, embedded in the binary, plus the system's `/etc/ssl/certs` where it exists. Update that pin to the newest Debian stable package before each release. Root removals only reach users through a new release, and if Anomaly or GitHub moved to a root missing from both stores, `thorn upgrade` would fail; the fallback is to rerun the direct installer or reinstall with the package manager.