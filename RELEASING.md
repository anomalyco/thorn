# Releasing Thorn

The engine is built locally on Linux x86-64. Do not upload the Blood compiler, its standard store, caches or local workspaces. The public workflow checks maintainer scripts, JavaScript syntax and example pins, and can distribute a prebuilt npm tarball.

1. Set `VERSION`. Use a clean checkout of `thorn` on `dev`, a trusted sibling `thorn-packages` checkout and the pinned Blood 0.0.2 toolchain. In the registry run `./registry index` with Node 22.18+.
2. Run `./build.sh && ./smoke.sh && tests/releases.sh && tests/profile.sh && tests/portable.sh && tests/acceptance.sh`.
3. Run `./scripts/release` with npm, makepkg and Ruby available. It stages only runtime files and tests the npm tarball from an isolated install. Inspect `dist/SHA256SUMS` and the contents of the archive. Use `readelf -l bin/thorn` and `readelf -d bin/thorn` to confirm no ELF interpreter or shared libraries are required. Verify a clean Ubuntu x86-64 install as well as the Arch package.
4. Create a GitHub release against that exact commit. Upload the raw `thorn-linux-x64` executable, Linux tarball, npm tarball, `PKGBUILD`, `thorn-bin.SRCINFO`, `thorn.rb` and `SHA256SUMS`.
5. Mirror `dist/thorn.rb` to `anomalyco/homebrew-tap` and `dist/{PKGBUILD,.SRCINFO}` to the `thorn-bin` AUR repository. These are binary packages; neither requires the compiler. Test the installed executable, a version listing, and a sandboxed build on Arch.
6. For subsequent npm releases configure trusted publishing for `@anomaly/thorn`, GitHub `anomalyco/thorn`, workflow `release.yml`, environment `release`, restricted to `dev`. Run the workflow with the release version and the SHA-256 of the npm tarball verified locally. The first npm publication needs an authenticated scope owner. Never republish a version or move an existing tag.
7. Recatalog and redeploy the on-demand cache builder with the new release and registry revision (`cache/README.md`, "Deploy the internal builder").
