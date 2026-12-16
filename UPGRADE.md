# Thorn self-upgrade

`thorn upgrade` explicitly follows Anomaly Release's `thorn/cli/stable`
manifest on Linux x64 and Apple Silicon. `thorn update` updates a lockfile.
No other command checks for a Thorn release. `THORN_OFFLINE=1` refuses the check.

The direct installer writes an `install.json` receipt beside the executable in
a private user-owned directory. Thorn checks the owner, permissions, running
executable and receipt before updating. Homebrew users run `brew upgrade thorn`.

## Publishing

1. Build Linux locally and [link the matching Apple Silicon executable](MACOS.md).
   Set `THORN_MAC_BINARY` to that file and `THORN_RELEASE_KEY` to the private
   Ed25519 signing key, outside the repository. Run `scripts/release` on Linux.
   This key is separate from the cache signing key.
2. Upload the files listed by `dist/SHA256SUMS` and the checksum file to
   the corresponding `vVERSION` GitHub release. The installer embeds the
   exact hashes and version.
3. Dispatch `.github/workflows/publish.yml` from `dev` with `version`, the
   reviewed SHA-256 of `SHA256SUMS` and `channel` (`dev` or `stable`). The
   workflow verifies both signatures and hashes before publishing through
   Anomaly Release using GitHub OIDC. It never receives the signing key.
4. Test the direct installer with an empty home and run `thorn upgrade`.
   Publish the generated `dist/thorn.rb` to the Homebrew tap.

The client fetches `https://anoma.ly/release/thorn/cli/stable.json` and
follows `linux-x64` or `macos-arm64` plus the corresponding `-sig` target.
Sign the bytes `anomaly.thorn.<os>-artifact.v1\n<lowercase sha256>\n` where
`<os>` is `linux` or `macos`. Each signature is 64 raw bytes. Keep the
public key in `src/upgrade.blood` and the publish workflow in sync.

The client follows the target digest, including rollbacks. A partial rollout
uses a local `.rollout` bucket; `required` bypasses rollout. Staging and
`--version` validation precede the final same-filesystem rename.

Run `tests/upgrade.sh` after `./build.sh` on Linux x64. It uses a disposable
key and loopback HTTPS fixture. The shipped client has no origin, key or
certificate override for testing.
