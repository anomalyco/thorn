# Thorn Bare-Metal Builder (`cache/builder/`)

Outbound-polling build daemon for Thorn's global binary cache, designed to run on
dedicated Inferno `builder` pool bare-metal boxes (Debian 13 + NVMe + `/dev/kvm`).

## Security Boundary

This machine is **strictly untrusted** with cache signing or storage credentials,
and every package build is further isolated inside a **fresh ephemeral KVM microVM**
(`THORN_BUILDER_VM=1`, default on):

- **Zero signing keys** — `CACHE_BUILD_SIGNING_KEY` stays strictly inside the
  `thorn-cache-builder` Cloudflare Worker.
- **Zero R2 credentials** — only the Coordinator Worker writes to R2 (`thorn-global-cache-v1`).
- **Zero inbound ports** — `inbound: []` in Inferno's `builder` pool (only Tailscale SSH
  for administration). All build coordination is outbound HTTPS polling authenticated with
  `BUILDER_TOKEN`.
- **Fresh KVM microVM per build** — `vm.mjs` boots `qemu-system-x86_64 -enable-kvm -cpu host
  -nodefaults -nographic -no-reboot` directly via `-kernel` + `-initrd` (no external
  downloads; built locally by `build-initrd.sh`). Even a full guest kernel exploit cannot
  read `BUILDER_TOKEN` or persist across builds.
- **Stripped environment** — `BUILDER_TOKEN`, `COORDINATOR_URL`, and all unrelated host env
  vars are stripped from the QEMU child process and disk-prep helpers (`sanitizedEnv`).
  Job inputs (`spec`, `plan`, `cores`, `cache`, `offline`) are written as one-value-per-file
  onto a read-only `virtio-blk` disk (never `source`d or placed on `/proc/cmdline`).
- **No host-kernel mount of guest filesystems** — the guest streams its outputs
  (`pack/`, `plan.json`, `index`, `build.log`, and `status` last) as a plain POSIX ustar
  archive directly onto a dedicated raw `virtio-blk` device (`thorn-out`). After QEMU exits,
  `extractOutputTar` in `vm.mjs` parses the tar in pure Node.js userspace (checksum check,
  strict filename allowlist, regular files only, no symlinks/hardlinks/devices/PAX, size
  caps, `O_EXCL | O_NOFOLLOW`, mode `0600`). Zero `mount`, zero `sudo`.
- **Zero store poisoning** — the optional warm store (`vm/store.img`) is attached
  `readonly=on` and overlaid with `overlayfs` onto the disposable scratch disk. The guest's
  `overlayfs` `upperdir` is **never** copied back to the host; the scratch disk is deleted
  unconditionally in `finally`. Inside the VM, `THORN_CACHE=1` pulls already-signed records
  from `https://anoma.ly/thorn/cache/v1/` (verified against Thorn's pinned Ed25519 key).
  `build-store-image.sh` can optionally build `vm/store.img` containing **only**
  `sources/<sha256>` files whose SHA-256 matches their filename (never `.pin` or `store/`).
- **No cross-package closure submits in VM mode** — opportunistic closure publishing is
  disabled when `THORN_BUILDER_VM=1`, so recipe JS never runs on the host and a compromised
  build of package A cannot submit a poisoned archive for dependency B.
- **Network isolation** — QEMU uses user-mode slirp (`-netdev user,ipv6=off`; omitted
  completely when `THORN_OFFLINE=1`) running as `thorn-builder`. Host `nftables` rules for
  `thorn-builder` block `127.0.0.0/8`, RFC1918, `169.254.0.0/16`, `100.64.0.0/10`, and
  private IPv6, which also blocks guest access to host loopback via `10.0.2.2`. Guest DNS
  uses `10.0.2.3`, which slirp forwards to the host's `/etc/resolv.conf` (keep public
  resolvers there, not `127.0.0.53`, when `127.0.0.0/8` is blocked).
- **Independent verification** — the host re-checks `sha256(plan.json)` before submitting,
  and the Coordinator Worker independently re-verifies `plan` against `approved.json`,
  checks the v3 pack index, record ID and identity hash, and streams SHA-256 into R2 before
  signing.

## VM Block Devices

All disks are pure `virtio-blk` (no `virtio-9p`) identified in `/init` by
`/sys/block/vd*/serial`:

| Serial | Mode | Format | Purpose |
| --- | --- | --- | --- |
| `thorn-ro` | `readonly=on` | ext4 (no journal) | `bin/thorn` + pinned `registry/` |
| `thorn-job` | `readonly=on` | ext4 (4 MiB) | `spec`, `plan`, `cores`, `cache`, `offline`, optional `platform` |
| `thorn-store` | `readonly=on` | ext4 (optional) | Read-only `overlayfs` lowerdir (`vm/store.img`) |
| `thorn-scratch` | read-write | sparse ext4 (64 GiB) | Disposable `overlayfs` upper/work + build scratch |
| `thorn-out` | read-write | sparse raw tar (4 GiB) | Userspace-parsed output stream (never mounted) |

## Layout on NVMe

```
/var/lib/thorn-builder/
  bin/thorn              # Pinned release binary (root:thorn-builder, verified vs release.json)
  registry/              # Pinned thorn-packages commit (root:thorn-builder)
  vm/
    vmlinuz              # Pinned copy of /boot/vmlinuz-<kver> matching initrd.img
    initrd.img           # Built by build-initrd.sh (busybox + decompressed .ko modules + /init)
    store.img            # Optional read-only SHA-256-verified sources image
  store/                 # Host THORN_HOME (direct mode only; never writable by VMs)
  work/                  # Per-job disposable VM disks and extracted pack files (not /tmp)
  builder/               # Installed cache/{builder,demand/jobs.mjs,demand/image/release.json}
/etc/thorn-builder/env   # Mode 0600: COORDINATOR_URL, BUILDER_TOKEN, optional overrides
```

## Setup & Updates (Debian 13 bare metal)

Run the repeatable bootstrap script as root (from a checkout of `thorn`):

```sh
sudo ./cache/builder/bootstrap.sh
```

Options: `--skip-apt`, `--skip-pins`, `--build-store-image`, `--no-restart`, `--kernel <kver>`.
It installs `qemu-system-x86` and `busybox-static`, adds `thorn-builder` to `kvm`, installs
and signature-verifies the pinned `thorn` binary and `thorn-packages` commit from
`cache/demand/image/release.json`, pins `vm/vmlinuz` + builds `vm/initrd.img`, installs
`thorn-builder.service`, and restarts the service if `/etc/thorn-builder/env` exists.

On a brand-new host, write `/etc/thorn-builder/env` (`0600 thorn-builder:thorn-builder`):

```sh
COORDINATOR_URL=https://anoma.ly/thorn/builder
BUILDER_TOKEN=<shared-secret-matching-worker-BUILDER_TOKEN>
THORN_CORES=8
THORN_CACHE=1
```

Then `sudo systemctl enable --now thorn-builder.service`.

After a host kernel upgrade, re-run `sudo /var/lib/thorn-builder/builder/cache/builder/bootstrap.sh --skip-apt --skip-pins`
(or call `build-initrd.sh <out> <kver>` directly and copy the matching `/boot/vmlinuz-<kver>`).

## Environment Variables

| Variable | Default | Notes |
| --- | --- | --- |
| `THORN_BUILDER_VM` | `1` | `1` = ephemeral KVM VM per build, `0` = direct mode (CI without `/dev/kvm`, Windows) |
| `THORN_BUILDER_PLATFORMS` | `linux-amd64` | Comma-separated `runsOn` host platforms sent in `POST /internal/claim` |
| `THORN_UPLOAD_PART_BYTES` | `33554432` (32 MiB) | Part size for staged R2 multipart uploads (max 64 MiB; R2 requires ≥ 5 MiB for non-final parts) |
| `THORN_UPLOAD_THRESHOLD_BYTES` | `52428800` (50 MiB) | Archives larger than this use multipart upload instead of single-request submit |
| `THORN_VM_QEMU` | `qemu-system-x86_64` | QEMU binary |
| `THORN_VM_KERNEL` | `/var/lib/thorn-builder/vm/vmlinuz` | Guest kernel image |
| `THORN_VM_INITRD` | `/var/lib/thorn-builder/vm/initrd.img` | Guest initramfs from `build-initrd.sh` |
| `THORN_VM_RO_IMAGE` | unset | Optional pre-built read-only `thorn-ro` ext4 image |
| `THORN_VM_STORE_IMAGE` | unset (`vm/store.img` in unit) | Optional read-only `overlayfs` lowerdir (attached only if present) |
| `THORN_VM_MEMORY_MB` | `max(2048, 75% of RAM)` | Guest RAM (not pre-allocated) |
| `THORN_VM_SCRATCH_SIZE` | `64G` | Sparse disposable scratch ext4 size |
| `THORN_VM_OUT_SIZE` | `4G` | Sparse disposable raw-tar output disk size |
| `THORN_VM_TIMEOUT_MS` | `21600000` (6h) | Hard QEMU timeout (`SIGTERM`, then `SIGKILL` after 5s) |

## Archive Size Limit & Multipart Upload (1 GiB)

`anoma.ly` is on the Cloudflare Pro plan, whose edge enforces a 100 MB maximum HTTP request
body size (HTTP 413 before the Worker runs). The Coordinator Worker (`cache/demand/jobs.mjs`,
`maxArchiveSize`) and VM output extractor (`vm.mjs`, `packBlob`) allow archives up to
`1_073_741_824` bytes (1 GiB):

- Archives **≤ 50 MiB** use the single-request `POST /internal/submit/<key>` fast path
  (verified with native `crypto.DigestStream` in Workers, pure-JS SHA-256 fallback in Node).
- Archives **> 50 MiB** use staged R2 multipart upload in 32 MiB parts:
  `POST /internal/submit/<key>/init` → `part/<n>` → `complete` (or `abort` on error).
  Parts upload to `staging/<key>-<uploadId>` with **no signature**. On `complete`, the
  Coordinator checks exact assembled size, signs `meta` for the verified `record.blob`, and
  streams the staged object into `v1/<key>` with R2's native `sha256` and
  `onlyIf: { etagDoesNotMatch: "*" }`, deleting the staging object in `finally`.

Note: direct `PUT` in `cache/worker.mjs` and `cache/publish.mjs` remain capped at 100 MB,
and the Thorn client download cap in `src/cache.blood` must also be raised in a Thorn
release for clients to download archives > 100 MB.

## Single-Shot, Drain & Direct Mode

Pass `--once` to claim and build at most one job and exit. Pass `--drain` (with optional
`--max-jobs <N>`, default `10`) to keep claiming and building until the queue returns `204`
or `N` jobs finish, then exit `0` (used by `.github/workflows/cache-builder.yml` on
ephemeral Blacksmith `linux-arm64` and `windows-amd64` runners). Set `THORN_BUILDER_VM=0`
only for ephemeral CI VMs or local runs without `/dev/kvm` (used by `tests/builder-e2e.mjs`):

```sh
THORN_BUILDER_VM=0 COORDINATOR_URL=http://127.0.0.1:8787 BUILDER_TOKEN=dev \
  node cache/builder/builder.mjs --once
```