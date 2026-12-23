# Thorn Bare-Metal Builder (`cache/builder/`)

Outbound-polling build daemon for Thorn's global binary cache, designed to run on
dedicated Inferno `builder` pool bare-metal boxes (Debian 13 + NVMe).

## Security Boundary

This machine is **strictly untrusted** with cache signing or storage credentials:

- **Zero signing keys** — `CACHE_BUILD_SIGNING_KEY` stays strictly inside the
  `thorn-cache-builder` Cloudflare Worker.
- **Zero R2 credentials** — only the Coordinator Worker writes to R2 (`thorn-global-cache-v1`).
- **Zero inbound ports** — `inbound: []` in Inferno's `builder` pool (only Tailscale SSH
  for administration). All build coordination is outbound HTTPS polling authenticated with
  `BUILDER_TOKEN`.
- **Independent verification** — the Coordinator Worker re-verifies the submitted `plan`
  against `approved.json`, checks the v3 pack index, record ID and identity hash, and
  computes SHA-256 while streaming the `.tar.zst` archive directly into R2 before signing.
  A compromised builder cannot forge a digest, publish an unapproved key, or sign arbitrary bytes.

## Layout on NVMe

```
/var/lib/thorn-builder/
  bin/thorn              # Pinned release binary (verified against release.json + release key)
  registry/              # Pinned thorn-packages commit matching cache/demand/image/release.json
  store/                 # Persistent THORN_HOME (reuses built & cached dependencies across jobs)
  work/                  # Per-job scratch pack directories (never in RAM-backed /tmp)
  builder/               # Checkout of thorn's cache/{builder,demand/jobs.mjs}
/etc/thorn-builder/env   # Mode 0600: COORDINATOR_URL, BUILDER_TOKEN, optional THORN_CORES
```

## Setup (Debian 13 bare metal)

1. Provision a `builder` pool box in Inferno (`infra/thermite.ts` creates `/var/lib/thorn-builder`,
   `/etc/thorn-builder`, user `thorn-builder`, and `user.max_user_namespaces = 65536`).
2. Install the pinned `thorn` binary and `thorn-packages` registry commit from
   `cache/demand/image/release.json` into `/var/lib/thorn-builder/{bin/thorn,registry}`.
3. Copy `cache/builder/` and `cache/demand/jobs.mjs` to `/var/lib/thorn-builder/builder/`.
4. Write `/etc/thorn-builder/env` (`0600 thorn-builder:thorn-builder`):
   ```sh
   COORDINATOR_URL=https://<coordinator-route>
   BUILDER_TOKEN=<shared-secret-matching-worker-BUILDER_TOKEN>
   THORN_CORES=8
   THORN_CACHE=1
   ```
5. Install and start the systemd unit:
   ```sh
   install -m 0644 cache/builder/thorn-builder.service /etc/systemd/system/thorn-builder.service
   systemctl daemon-reload
   systemctl enable --now thorn-builder.service
   ```

## Updating Pins

After a Thorn release or `thorn-packages` update:

1. Run `node cache/demand/catalog.mjs <version> <revision>` to regenerate `image/approved.json`
   and `image/release.json`.
2. Deploy the Coordinator Worker (`cache/demand/deploy`).
3. Update `/var/lib/thorn-builder/bin/thorn` and `/var/lib/thorn-builder/registry` on the
   builder box to match `image/release.json`, then `systemctl restart thorn-builder`.

## Single-Shot Mode

Pass `--once` to claim and build at most one job and exit (used by `tests/builder-e2e.mjs`):

```sh
COORDINATOR_URL=http://127.0.0.1:8787 BUILDER_TOKEN=dev node cache/builder/builder.mjs --once
```