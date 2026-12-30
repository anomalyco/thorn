#!/usr/bin/env bash
# Repeatable deploy/update script for thorn-builder on a Debian 13 Inferno
# builder host (e.g. vultr-ewr-builder-1001, vultr-ewr-builder-2001).
#
# Does NOT touch ufw, nftables, infernod, or /etc/thorn-builder/env secrets.
#
# Usage: sudo ./cache/builder/bootstrap.sh [options]
#   --skip-apt           Skip apt-get package installation
#   --skip-pins          Keep existing /var/lib/thorn-builder/{bin/thorn,registry}
#   --build-store-image  Build read-only vm/store.img from verified store/sources
#   --no-restart         Install files and daemon-reload without restarting service
#   --kernel <kver>      Kernel version for vmlinuz + initrd (default: uname -r)
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "error: bootstrap.sh must run as root" >&2
  exit 1
fi

SKIP_APT=0
SKIP_PINS=0
BUILD_STORE=0
NO_RESTART=0
KVER="$(uname -r)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-apt) SKIP_APT=1 ;;
    --skip-pins) SKIP_PINS=1 ;;
    --build-store-image) BUILD_STORE=1 ;;
    --no-restart) NO_RESTART=1 ;;
    --kernel) KVER="${2:-}"; shift ;;
    *) echo "error: unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_CACHE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BASE="/var/lib/thorn-builder"
RELEASE_JSON="$REPO_CACHE_DIR/demand/image/release.json"
RELEASE_KEY="283b72400871191a76edd2680d03ce48df5969ae4259ab4494481694532f9441"

if [[ "$SKIP_APT" -eq 0 ]]; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y --no-install-recommends \
    qemu-system-x86 busybox-static cpio e2fsprogs kmod xz-utils gzip \
    ca-certificates curl git nodejs
fi

if ! id -u thorn-builder >/dev/null 2>&1; then
  useradd --system --home-dir "$BASE" --shell /usr/sbin/nologin thorn-builder
fi
if getent group kvm >/dev/null 2>&1; then
  usermod -aG kvm thorn-builder
fi

install -d -m 0750 -o root -g thorn-builder /etc/thorn-builder
install -d -m 0750 -o thorn-builder -g thorn-builder "$BASE"
install -d -m 0750 -o thorn-builder -g thorn-builder "$BASE/work" "$BASE/store"
install -d -m 0755 -o root -g thorn-builder \
  "$BASE/bin" "$BASE/vm" \
  "$BASE/builder/cache/builder" "$BASE/builder/cache/demand/image"

# Install builder code (root-owned, read-only to thorn-builder).
install -m 0755 -o root -g thorn-builder "$SCRIPT_DIR/builder.mjs" "$BASE/builder/cache/builder/builder.mjs"
install -m 0644 -o root -g thorn-builder "$SCRIPT_DIR/vm.mjs" "$BASE/builder/cache/builder/vm.mjs"
install -m 0644 -o root -g thorn-builder "$SCRIPT_DIR/vm-darwin.mjs" "$BASE/builder/cache/builder/vm-darwin.mjs"
install -m 0755 -o root -g thorn-builder "$SCRIPT_DIR/build-initrd.sh" "$BASE/builder/cache/builder/build-initrd.sh"
install -m 0755 -o root -g thorn-builder "$SCRIPT_DIR/build-store-image.sh" "$BASE/builder/cache/builder/build-store-image.sh"
install -m 0755 -o root -g thorn-builder "$SCRIPT_DIR/bootstrap.sh" "$BASE/builder/cache/builder/bootstrap.sh"
install -m 0644 -o root -g thorn-builder "$SCRIPT_DIR/thorn-builder.service" "$BASE/builder/cache/builder/thorn-builder.service"
install -m 0644 -o root -g thorn-builder "$REPO_CACHE_DIR/demand/jobs.mjs" "$BASE/builder/cache/demand/jobs.mjs"
if [[ -f "$RELEASE_JSON" ]]; then
  install -m 0644 -o root -g thorn-builder "$RELEASE_JSON" "$BASE/builder/cache/demand/image/release.json"
fi

# Install pinned, signature-verified thorn binary and thorn-packages registry.
if [[ "$SKIP_PINS" -eq 0 ]]; then
  if [[ ! -f "$RELEASE_JSON" ]]; then
    echo "error: missing $RELEASE_JSON (pass --skip-pins to keep existing pins)" >&2
    exit 1
  fi
  read -r VERSION EXPECTED_SHA REG_REV < <(
    node -e 'const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); console.log(r.version, r.sha256, r.registry)' "$RELEASE_JSON"
  )

  cur_sha=""
  if [[ -f "$BASE/bin/thorn" ]]; then
    cur_sha="$(sha256sum "$BASE/bin/thorn" | awk '{print $1}')"
  fi
  if [[ "$cur_sha" != "$EXPECTED_SHA" ]]; then
    echo "installing thorn v${VERSION} (${EXPECTED_SHA:0:12})..."
    tmp_bin="$(mktemp "$BASE/bin/.thorn.XXXXXX")"
    tmp_sig="${tmp_bin}.sig"
    trap 'rm -f "$tmp_bin" "$tmp_sig"' EXIT
    url="https://github.com/anomalyco/thorn/releases/download/v${VERSION}/thorn-linux-x64"
    curl -fsSL "$url" -o "$tmp_bin"
    curl -fsSL "${url}.sig" -o "$tmp_sig"
    node -e '
      const { createHash, createPublicKey, verify } = require("crypto");
      const fs = require("fs");
      const [binPath, sigPath, expected, pubHex] = process.argv.slice(1);
      const bin = fs.readFileSync(binPath);
      const sig = fs.readFileSync(sigPath);
      const sha = createHash("sha256").update(bin).digest("hex");
      if (sha !== expected) throw Error(`sha256 mismatch: got ${sha}, expected ${expected}`);
      const key = createPublicKey({
        key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(pubHex, "hex")]),
        format: "der",
        type: "spki",
      });
      if (!verify(null, Buffer.from(`anomaly.thorn.linux-artifact.v1\n${sha}\n`), key, sig)) {
        throw Error("invalid Thorn release signature");
      }
    ' "$tmp_bin" "$tmp_sig" "$EXPECTED_SHA" "$RELEASE_KEY"
    rm -f "$tmp_sig"
    chown root:thorn-builder "$tmp_bin"
    chmod 0755 "$tmp_bin"
    mv -f "$tmp_bin" "$BASE/bin/thorn"
    trap - EXIT
  fi

  cur_rev="$(cat "$BASE/registry/.revision" 2>/dev/null || true)"
  if [[ "$cur_rev" != "$REG_REV" ]]; then
    echo "installing thorn-packages @ ${REG_REV:0:12}..."
    tmp_reg="$(mktemp -d "$BASE/.registry.XXXXXX")"
    curl -fsSL "https://github.com/anomalyco/thorn-packages/archive/${REG_REV}.tar.gz" \
      | tar -xzf - --strip-components=1 -C "$tmp_reg"
    printf '%s\n' "$REG_REV" > "$tmp_reg/.revision"
    chown -R root:thorn-builder "$tmp_reg"
    chmod -R a+rX,go-w "$tmp_reg"
    rm -rf "$BASE/registry.old"
    if [[ -d "$BASE/registry" ]]; then mv "$BASE/registry" "$BASE/registry.old"; fi
    mv "$tmp_reg" "$BASE/registry"
    rm -rf "$BASE/registry.old"
  fi
fi

# Pin vmlinuz and initrd.img together so kernel upgrades never mismatch modules.
VMLINUZ="/boot/vmlinuz-${KVER}"
if [[ ! -r "$VMLINUZ" ]]; then
  echo "error: kernel image not found: $VMLINUZ" >&2
  exit 1
fi
install -m 0644 -o root -g thorn-builder "$VMLINUZ" "$BASE/vm/vmlinuz.new"
mv -f "$BASE/vm/vmlinuz.new" "$BASE/vm/vmlinuz"
"$BASE/builder/cache/builder/build-initrd.sh" "$BASE/vm/initrd.img" "$KVER"
chown root:thorn-builder "$BASE/vm/initrd.img"

if [[ "$BUILD_STORE" -eq 1 && -d "$BASE/store/sources" ]]; then
  "$BASE/builder/cache/builder/build-store-image.sh" "$BASE/store/sources" "$BASE/vm/store.img"
  chown root:thorn-builder "$BASE/vm/store.img"
fi

install -m 0644 -o root -g root "$SCRIPT_DIR/thorn-builder.service" /etc/systemd/system/thorn-builder.service
systemctl daemon-reload

if [[ ! -f /etc/thorn-builder/env ]]; then
  echo "note: /etc/thorn-builder/env does not exist yet; create it (mode 0600, thorn-builder:thorn-builder)"
  echo "      with COORDINATOR_URL and BUILDER_TOKEN, then run: systemctl enable --now thorn-builder"
elif [[ "$NO_RESTART" -eq 0 ]]; then
  systemctl enable thorn-builder.service
  systemctl restart thorn-builder.service
  echo "thorn-builder.service restarted (KVM VM mode, kernel $KVER)"
else
  echo "installed thorn-builder (kernel $KVER); skipped service restart (--no-restart)"
fi