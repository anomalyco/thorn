# Thorn self-upgrade

`thorn upgrade` explicitly follows Anomaly Release's `thorn/cli/stable`
manifest on Linux x64. `thorn update` updates a lockfile. No other command
checks for a Thorn release. `THORN_OFFLINE=1` refuses the check.

**Not live:** the Release registry entry, signing key, signed targets and
direct installer are prerequisites. Current source builds and package-manager
installs have no direct receipt. Upgrade those using their original method.

## Direct-install contract

- Install the raw executable as `thorn` in a dedicated user-owned directory
  not writable by group or others. A symlink on PATH is fine. The installer
  writes `install.json` there, owned by the same user, with `root` set to
  the canonical absolute directory, for example:

  ```json
  {"app":"thorn","artifact":"cli","channel":"stable","method":"direct","root":"/home/me/.local/share/thorn-cli"}
  ```

- Pin the 32-byte Ed25519 public key in `native/upgrade.c` as a C string
  of `\xNN` escapes. The empty pin currently fails closed. Never ship a
  fixture key or embed a private key.
- The schema-1 manifest at `https://anoma.ly/release/thorn/cli/stable.json`
  must include `linux-x64` (raw executable) and `linux-x64-sig` (64 raw
  signature bytes). Following Hex's Linux convention, sign the exact bytes
  `anomaly.thorn.linux-artifact.v1\n<lowercase executable sha256>\n` with
  Ed25519. Both targets need immutable Release file paths, sizes and SHA-256.
- The client follows the target digest, including rollbacks. A partial rollout
  uses a local `.rollout` bucket; `required` bypasses rollout. Staging and
  `--version` validation precede the final same-filesystem rename.

Run `tests/upgrade.sh` after `./build.sh` on Linux x64. It builds a separate
copy with a disposable key and loopback HTTPS fixture. The installed client
has no URL, key or certificate override for testing.
