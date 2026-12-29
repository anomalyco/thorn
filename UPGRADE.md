# Thorn self-upgrade

`thorn upgrade` explicitly follows Anomaly Release's `thorn/cli/stable`
manifest on Linux (x64 and arm64), Apple Silicon, and Windows x64. `thorn update` updates a lockfile.
No other command checks for a Thorn release. `THORN_OFFLINE=1` refuses the check.

The direct installer writes an `install.json` receipt beside the executable in
a private user-owned directory. Thorn checks the owner, permissions, running
executable and receipt before updating. Homebrew users run
`brew upgrade anomalyco/tap/thorn`; npm users upgrade `@anomaly/thorn`.

The client fetches `https://anoma.ly/release/thorn/cli/stable.json` and
follows `linux-x64`, `linux-arm64`, `macos-arm64`, or `windows-x64` plus the `-sig-v2` signature, which
binds the channel, version and digest ([RELEASING.md](RELEASING.md)). The
manifest itself is unsigned, so the client also refuses:

- a release older than the running version,
- a manifest whose `sequence` is lower than the highest one this install has
  accepted, kept in `release.json` beside the receipt,
- a version listed in `revoked_versions`.

`thorn upgrade --allow-downgrade` accepts an older release or manifest, such
as a deliberate rollback, and also accepts a release that only carries the
older digest signature. A running version listed in `revoked_versions`
upgrades even during a partial rollout. An unsigned manifest can still hold an
install on its current release; it can't move it to an older or unsigned one.

A partial rollout uses a local `.rollout` bucket, regenerated if it is
unreadable; `required` bypasses rollout. Staging and `--version` validation
precede the final same-filesystem rename. If `thorn upgrade` can't reach
Anomaly Release, rerun the direct installer from
`https://github.com/anomalyco/thorn/releases/latest/download/install.sh`.

Run `tests/upgrade.sh` after `./build.sh` on Linux x64. It uses a disposable
key and loopback HTTPS fixture. The shipped client has no origin, key or
certificate override for testing.
