#!/usr/bin/env bash
# Build a minimal, self-contained initramfs for Thorn's ephemeral KVM build VMs.
# Usage: build-initrd.sh <output-initrd.img> [kernel-version]
#
# Uses busybox (busybox-static preferred), cpio, gzip, and the host kernel's
# virtio/ext4/overlay modules (decompressed to plain .ko in dependency order so
# busybox insmod works regardless of module compression settings).
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

OUT="${1:-}"
KVER="${2:-$(uname -r)}"
if [[ -z "$OUT" ]]; then
  echo "usage: $0 <output-initrd.img> [kernel-version]" >&2
  exit 2
fi

OUT_DIR="$(cd "$(dirname "$OUT")" && pwd)"
OUT_PATH="${OUT_DIR}/$(basename "$OUT")"
MODULES_DIR="${MODULES_DIR:-/lib/modules/${KVER}}"
CA_BUNDLE="${CA_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}"
BUSYBOX="${BUSYBOX:-$(command -v busybox || true)}"
WORK_PARENT="${WORK_PARENT:-$OUT_DIR}"

if [[ -z "$BUSYBOX" || ! -x "$BUSYBOX" ]]; then
  echo "error: busybox not found (install busybox-static)" >&2
  exit 1
fi
for tool in cpio gzip modprobe; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: required tool '$tool' not found" >&2
    exit 1
  fi
done
if [[ ! -d "$MODULES_DIR" ]]; then
  echo "error: kernel modules directory not found: $MODULES_DIR" >&2
  exit 1
fi

STAGE="$(mktemp -d "${WORK_PARENT}/.initrd-build.XXXXXX")"
chmod 0755 "$STAGE"
TMP_OUT="${STAGE}.img"
cleanup() {
  rm -rf "$STAGE" "$TMP_OUT"
}
trap cleanup EXIT

mkdir -p \
  "$STAGE/bin" "$STAGE/sbin" "$STAGE/usr/bin" "$STAGE/usr/sbin" \
  "$STAGE/etc/ssl/certs" "$STAGE/lib/modules" \
  "$STAGE/proc" "$STAGE/sys" "$STAGE/dev" "$STAGE/tmp" "$STAGE/run" "$STAGE/root" \
  "$STAGE/mnt/ro" "$STAGE/mnt/job" "$STAGE/mnt/ro-store" "$STAGE/mnt/scratch" "$STAGE/mnt/home"

install -m 0755 "$BUSYBOX" "$STAGE/bin/busybox"

# Prefer busybox-static; if dynamically linked, copy its shared library deps.
if command -v ldd >/dev/null 2>&1; then
  ldd_out="$(ldd "$BUSYBOX" 2>&1 || true)"
  if printf '%s\n' "$ldd_out" | grep -q '=> /'; then
    echo "note: $BUSYBOX is dynamically linked; copying shared libraries (busybox-static is preferred)" >&2
    while IFS= read -r lib; do
      [[ -n "$lib" && -e "$lib" ]] || continue
      mkdir -p "$STAGE$(dirname "$lib")"
      cp -L "$lib" "$STAGE$lib"
    done < <(printf '%s\n' "$ldd_out" | awk '/=> \// { print $3 } /^[[:space:]]*\// { print $1 }')
  fi
fi

# Install busybox applet symlinks into /bin (and /sbin for init/mount/insmod/poweroff).
while IFS= read -r applet; do
  [[ -n "$applet" && "$applet" != "busybox" ]] || continue
  ln -sf busybox "$STAGE/bin/$applet"
done < <("$BUSYBOX" --list)
for sbin_applet in init insmod mount umount poweroff reboot ip ifconfig route blockdev; do
  if [[ -e "$STAGE/bin/$sbin_applet" ]]; then
    ln -sf "../bin/busybox" "$STAGE/sbin/$sbin_applet"
  fi
done

# Collect required kernel modules in dependency order, skipping built-ins.
# Decompress .ko.{xz,zst,gz} to plain .ko so busybox insmod always succeeds.
REQUIRED_MODS=(virtio_pci virtio_blk virtio_net ext4 overlay)
OPTIONAL_MODS=(virtio_rng)
declare -A SEEN_MODS=()
: > "$STAGE/etc/modules.load"

add_module() {
  local mod="$1"
  local required="$2"
  local deps
  if ! deps="$(modprobe -S "$KVER" -d "$(dirname "$(dirname "$(dirname "$MODULES_DIR")")")" --show-depends "$mod" 2>/dev/null)"; then
    if ! deps="$(modprobe -S "$KVER" --show-depends "$mod" 2>/dev/null)"; then
      if [[ "$required" == "1" ]]; then
        echo "error: failed to resolve kernel module '$mod' for $KVER" >&2
        exit 1
      fi
      return 0
    fi
  fi
  local action path _rest
  while read -r action path _rest; do
    [[ "$action" == "insmod" && -n "$path" ]] || continue
    [[ -n "${SEEN_MODS[$path]:-}" ]] && continue
    SEEN_MODS["$path"]=1
    local base dest
    base="$(basename "$path")"
    case "$base" in
      *.ko.xz)
        command -v xz >/dev/null 2>&1 || { echo "error: xz required to decompress $path" >&2; exit 1; }
        dest="/lib/modules/${base%.xz}"
        xz -dc "$path" > "$STAGE$dest"
        ;;
      *.ko.zst)
        command -v zstd >/dev/null 2>&1 || { echo "error: zstd required to decompress $path" >&2; exit 1; }
        dest="/lib/modules/${base%.zst}"
        zstd -q -dc "$path" > "$STAGE$dest"
        ;;
      *.ko.gz)
        dest="/lib/modules/${base%.gz}"
        gzip -dc "$path" > "$STAGE$dest"
        ;;
      *.ko)
        dest="/lib/modules/${base}"
        cp "$path" "$STAGE$dest"
        ;;
      *)
        echo "error: unrecognized module extension: $path" >&2
        exit 1
        ;;
    esac
    printf '%s\n' "$dest" >> "$STAGE/etc/modules.load"
  done <<< "$deps"
}

for m in "${REQUIRED_MODS[@]}"; do add_module "$m" 1; done
for m in "${OPTIONAL_MODS[@]}"; do add_module "$m" 0; done

# Include host CA bundle if available (Thorn also bundles its own ca.pem).
if [[ -r "$CA_BUNDLE" ]]; then
  install -m 0644 "$CA_BUNDLE" "$STAGE/etc/ssl/certs/ca-certificates.crt"
fi

# Include C.utf8 locale so statically-linked glibc setlocale(LC_CTYPE, "C.UTF-8")
# succeeds and libarchive can extract archives with UTF-8 pathnames (e.g. gcc, go).
if [[ -d /usr/lib/locale/C.utf8 ]]; then
  mkdir -p "$STAGE/usr/lib/locale"
  cp -a /usr/lib/locale/C.utf8 "$STAGE/usr/lib/locale/C.utf8"
  chmod -R a+rX "$STAGE/usr/lib/locale"
fi

cat > "$STAGE/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
builder:x:1000:1000:builder:/mnt/home:/bin/sh
nobody:x:65534:65534:nobody:/:/bin/false
EOF

cat > "$STAGE/etc/group" <<'EOF'
root:x:0:
tty:x:5:
builder:x:1000:
nogroup:x:65534:
EOF

cat > "$STAGE/etc/hosts" <<'EOF'
127.0.0.1 localhost
::1 localhost
EOF

cat > "$STAGE/etc/nsswitch.conf" <<'EOF'
passwd: files
group: files
hosts: files dns
EOF

cat > "$STAGE/etc/resolv.conf" <<'EOF'
nameserver 10.0.2.3
EOF

cat > "$STAGE/init" <<'EOF'
#!/bin/sh
# Ephemeral KVM guest init for a single Thorn package build.
# Never receives BUILDER_TOKEN or any host credentials.
export PATH=/bin:/sbin:/usr/bin:/usr/sbin

OUT_DEV=""
OUT_DIR=""
RAW_LOG=""
FLUSHED=0

shutdown_vm() {
  sync
  umount /mnt/home 2>/dev/null || true
  umount /mnt/ro-store 2>/dev/null || true
  umount /mnt/scratch 2>/dev/null || true
  umount /mnt/job 2>/dev/null || true
  umount /mnt/ro 2>/dev/null || true
  sync
  poweroff -f 2>/dev/null || true
  echo o > /proc/sysrq-trigger 2>/dev/null || true
  while :; do sleep 3600; done
}

flush_output() {
  status_msg="$1"
  [ "$FLUSHED" = "1" ] && return 0
  FLUSHED=1
  if [ -z "$OUT_DEV" ] || [ ! -b "$OUT_DEV" ]; then
    echo "thorn-vm: cannot write output ($status_msg): no output device"
    return 1
  fi
  if [ -z "$OUT_DIR" ] || [ ! -d "$OUT_DIR" ]; then
    OUT_DIR=/tmp/out
    mkdir -p "$OUT_DIR"
  fi
  if [ -n "$RAW_LOG" ] && [ -f "$RAW_LOG" ]; then
    tail -c 524288 "$RAW_LOG" > "$OUT_DIR/build.log" 2>/dev/null || true
  fi
  printf '%s\n' "$status_msg" > "$OUT_DIR/status"

  # Stream a plain POSIX ustar archive to the raw output block device.
  # Write `status` last so a truncated stream is never mistaken for complete.
  # The host parses this tar in userspace and never mounts a guest filesystem.
  items=""
  for name in pack plan.json index build.log; do
    if [ -e "$OUT_DIR/$name" ]; then
      items="$items $name"
    fi
  done
  items="$items status"
  # shellcheck disable=SC2086
  if ! tar -cf - -C "$OUT_DIR" $items > "$OUT_DEV"; then
    echo "thorn-vm: failed to stream output tar to $OUT_DEV"
  fi
  sync
  blockdev --flushbufs "$OUT_DEV" 2>/dev/null || true
}

fail_vm() {
  msg="$1"
  echo "thorn-vm: $msg"
  flush_output "$msg"
  shutdown_vm
}

find_disk() {
  want="$1"
  for s in /sys/block/vd*/serial; do
    [ -r "$s" ] || continue
    val="$(cat "$s" 2>/dev/null || true)"
    if [ "$val" = "$want" ]; then
      dev="${s%/serial}"
      echo "/dev/${dev##*/}"
      return 0
    fi
  done
  return 1
}

wait_disk() {
  want="$1"
  i=0
  while [ "$i" -lt 50 ]; do
    d="$(find_disk "$want" || true)"
    if [ -n "$d" ] && [ -b "$d" ]; then
      echo "$d"
      return 0
    fi
    sleep 0.1 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  return 1
}

# 1. Core virtual filesystems. Keep /proc completely free of overmounts so
#    Casket can mount a fresh proc inside its unprivileged user+pid namespace.
mount -t proc proc /proc || fail_vm "mount /proc failed"
mount -t sysfs sysfs /sys || fail_vm "mount /sys failed"
if ! grep -q ' /dev ' /proc/mounts; then
  mount -t devtmpfs devtmpfs /dev || fail_vm "mount /dev failed"
fi
mkdir -p /dev/pts /dev/shm /tmp /run
mount -t devpts -o gid=5,mode=620,ptmxmode=0666 devpts /dev/pts 2>/dev/null || true
chmod 0666 /dev/ptmx 2>/dev/null || true
mount -t tmpfs -o mode=1777 tmpfs /dev/shm || true
mount -t tmpfs -o mode=1777 tmpfs /tmp || fail_vm "mount /tmp failed"
mount -t tmpfs -o mode=0755 tmpfs /run || true
ln -sf /proc/self/fd /dev/fd 2>/dev/null || true
ln -sf /proc/self/fd/0 /dev/stdin 2>/dev/null || true
ln -sf /proc/self/fd/1 /dev/stdout 2>/dev/null || true
ln -sf /proc/self/fd/2 /dev/stderr 2>/dev/null || true

# 2. Ensure unprivileged user namespaces are enabled for Casket.
[ -w /proc/sys/user/max_user_namespaces ] && echo 65536 > /proc/sys/user/max_user_namespaces
[ -w /proc/sys/kernel/unprivileged_userns_clone ] && echo 1 > /proc/sys/kernel/unprivileged_userns_clone

# 3. Load kernel modules in dependency order.
if [ -r /etc/modules.load ]; then
  while IFS= read -r mod; do
    [ -n "$mod" ] || continue
    insmod "$mod" 2>/dev/null || true
  done < /etc/modules.load
fi

# 4. Locate virtio-blk devices by serial.
OUT_DEV="$(wait_disk thorn-out || true)"
[ -n "$OUT_DEV" ] || fail_vm "missing thorn-out disk"
RO_DEV="$(wait_disk thorn-ro || true)"
[ -n "$RO_DEV" ] || fail_vm "missing thorn-ro disk"
JOB_DEV="$(wait_disk thorn-job || true)"
[ -n "$JOB_DEV" ] || fail_vm "missing thorn-job disk"
SCRATCH_DEV="$(wait_disk thorn-scratch || true)"
[ -n "$SCRATCH_DEV" ] || fail_vm "missing thorn-scratch disk"
STORE_DEV="$(find_disk thorn-store || true)"

# 5. Mount disks. Do NOT pass noexec/noatime/nodiratime on /mnt/scratch or
#    /mnt/home: those become locked flags in a user namespace and cause
#    Casket's MS_BIND|MS_REMOUNT to fail with EPERM.
mount -t ext4 -o ro,noload "$RO_DEV" /mnt/ro || fail_vm "mount thorn-ro failed"
mount -t ext4 -o ro,noload "$JOB_DEV" /mnt/job || fail_vm "mount thorn-job failed"
mount -t ext4 -o rw "$SCRATCH_DEV" /mnt/scratch || fail_vm "mount thorn-scratch failed"

OUT_DIR=/mnt/scratch/out
RAW_LOG=/mnt/scratch/build.log
mkdir -p "$OUT_DIR/pack" /mnt/scratch/tmp
chmod 1777 /mnt/scratch/tmp
: > "$RAW_LOG"

if [ -n "$STORE_DEV" ] && [ -b "$STORE_DEV" ]; then
  mount -t ext4 -o ro,noload "$STORE_DEV" /mnt/ro-store || fail_vm "mount thorn-store failed"
  mkdir -p /mnt/scratch/upper /mnt/scratch/work
  mount -t overlay overlay \
    -o lowerdir=/mnt/ro-store,upperdir=/mnt/scratch/upper,workdir=/mnt/scratch/work \
    /mnt/home || fail_vm "mount overlayfs failed"
else
  mkdir -p /mnt/scratch/home
  mount --bind /mnt/scratch/home /mnt/home || fail_vm "mount /mnt/home failed"
fi

# 6. Read and validate job spec (one value per file; never source/eval).
SPEC="$(cat /mnt/job/spec 2>/dev/null || true)"
EXPECTED_PLAN="$(cat /mnt/job/plan 2>/dev/null || true)"
CORES="$(cat /mnt/job/cores 2>/dev/null || true)"
CACHE="$(cat /mnt/job/cache 2>/dev/null || true)"
OFFLINE="$(cat /mnt/job/offline 2>/dev/null || true)"
PLATFORM="$(cat /mnt/job/platform 2>/dev/null || true)"

case "$SPEC" in
  ""|*[!a-z0-9@.-]*) fail_vm "invalid job spec" ;;
esac
if [ "${#EXPECTED_PLAN}" -ne 64 ]; then
  fail_vm "invalid expected plan"
fi
case "$EXPECTED_PLAN" in
  *[!a-f0-9]*) fail_vm "invalid expected plan" ;;
esac
case "$CORES" in
  ""|0|*[!0-9]*) fail_vm "invalid cores" ;;
esac
case "$CACHE" in
  0|1) ;;
  *) fail_vm "invalid cache flag" ;;
esac
if [ -n "$PLATFORM" ]; then
  case "$PLATFORM" in
    *[!a-z0-9-]*|-*|*-|*--*) fail_vm "invalid platform" ;;
    *-*) ;;
    *) fail_vm "invalid platform" ;;
  esac
fi

# 7. Bring up loopback and (unless offline) static QEMU slirp networking.
if command -v ip >/dev/null 2>&1; then
  ip link set lo up 2>/dev/null || true
else
  ifconfig lo 127.0.0.1 up 2>/dev/null || true
fi

if [ "$OFFLINE" != "1" ]; then
  IFACE=""
  i=0
  while [ "$i" -lt 30 ]; do
    for n in /sys/class/net/*; do
      name="${n##*/}"
      if [ "$name" != "lo" ] && [ -e "$n" ]; then
        IFACE="$name"
        break
      fi
    done
    [ -n "$IFACE" ] && break
    sleep 0.1 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  if [ -n "$IFACE" ]; then
    if command -v ip >/dev/null 2>&1; then
      ip addr add 10.0.2.15/24 dev "$IFACE" || fail_vm "ip addr failed"
      ip link set "$IFACE" up || fail_vm "ip link up failed"
      ip route add default via 10.0.2.2 dev "$IFACE" || fail_vm "ip route failed"
    else
      ifconfig "$IFACE" 10.0.2.15 netmask 255.255.255.0 up || fail_vm "ifconfig failed"
      route add default gw 10.0.2.2 dev "$IFACE" || fail_vm "route failed"
    fi
  fi
fi

# 8. Prepare minimal environment and drop to unprivileged builder UID (1000).
chmod 0755 /
rm -f /mnt/home/lock 2>/dev/null || true
DROP_MODE="none"
if command -v setuidgid >/dev/null 2>&1; then
  DROP_MODE="setuidgid"
elif command -v su >/dev/null 2>&1; then
  DROP_MODE="su"
fi
if [ "$DROP_MODE" != "none" ]; then
  chown 1000:1000 /mnt/home "$OUT_DIR" "$OUT_DIR/pack"
  for sub in store sources tmp git recipes runtime; do
    [ -d "/mnt/home/$sub" ] && chown 1000:1000 "/mnt/home/$sub" 2>/dev/null || true
  done
fi

run_thorn() {
  # Build a clean environment with zero inherited variables.
  offline_arg=""
  if [ "$OFFLINE" = "1" ]; then
    offline_arg="THORN_OFFLINE=1"
  fi
  case "$DROP_MODE" in
    setuidgid)
      # shellcheck disable=SC2086
      env -i \
        PATH=/bin:/usr/bin \
        HOME=/mnt/home \
        TMPDIR=/mnt/scratch/tmp \
        LC_ALL=C.UTF-8 \
        LOCPATH=/usr/lib/locale \
        SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
        THORN_HOME=/mnt/home \
        THORN_REGISTRY=/mnt/ro/registry \
        THORN_CORES="$CORES" \
        THORN_CACHE="$CACHE" \
        $offline_arg \
        setuidgid builder /mnt/ro/bin/thorn "$@"
      ;;
    su)
      # shellcheck disable=SC2086
      env -i \
        PATH=/bin:/usr/bin \
        HOME=/mnt/home \
        TMPDIR=/mnt/scratch/tmp \
        LC_ALL=C.UTF-8 \
        LOCPATH=/usr/lib/locale \
        SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
        THORN_HOME=/mnt/home \
        THORN_REGISTRY=/mnt/ro/registry \
        THORN_CORES="$CORES" \
        THORN_CACHE="$CACHE" \
        $offline_arg \
        su -p -s /bin/sh builder -c 'exec "$0" "$@"' -- /mnt/ro/bin/thorn "$@"
      ;;
    *)
      # shellcheck disable=SC2086
      env -i \
        PATH=/bin:/usr/bin \
        HOME=/mnt/home \
        TMPDIR=/mnt/scratch/tmp \
        LC_ALL=C.UTF-8 \
        LOCPATH=/usr/lib/locale \
        SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
        THORN_HOME=/mnt/home \
        THORN_REGISTRY=/mnt/ro/registry \
        THORN_CORES="$CORES" \
        THORN_CACHE="$CACHE" \
        $offline_arg \
        /mnt/ro/bin/thorn "$@"
      ;;
  esac
}

# 9. Run thorn plan, verify plan digest, then run thorn pack.
if [ -n "$PLATFORM" ]; then
  if run_thorn plan "$SPEC" --json --platform "$PLATFORM" > "$OUT_DIR/plan.json" 2>> "$RAW_LOG"; then
    :
  else
    rc=$?
    fail_vm "plan exited $rc"
  fi
else
  if run_thorn plan "$SPEC" --json > "$OUT_DIR/plan.json" 2>> "$RAW_LOG"; then
    :
  else
    rc=$?
    fail_vm "plan exited $rc"
  fi
fi

ACTUAL_PLAN="$(sha256sum "$OUT_DIR/plan.json" | awk '{print $1}')"
if [ "$ACTUAL_PLAN" != "$EXPECTED_PLAN" ]; then
  fail_vm "plan mismatch"
fi

if [ -n "$PLATFORM" ]; then
  if run_thorn pack "$OUT_DIR/pack" "$SPEC" --platform "$PLATFORM" > "$OUT_DIR/index" 2>> "$RAW_LOG"; then
    :
  else
    rc=$?
    fail_vm "pack exited $rc"
  fi
else
  if run_thorn pack "$OUT_DIR/pack" "$SPEC" > "$OUT_DIR/index" 2>> "$RAW_LOG"; then
    :
  else
    rc=$?
    fail_vm "pack exited $rc"
  fi
fi

flush_output "ok"
shutdown_vm
EOF
chmod 0755 "$STAGE/init"

(
  cd "$STAGE"
  find . -print0 | LC_ALL=C sort -z | cpio --null -o -H newc --owner 0:0 --quiet | gzip -1
) > "$TMP_OUT"
chmod 0644 "$TMP_OUT"
mv -f "$TMP_OUT" "$OUT_PATH"
echo "wrote $OUT_PATH ($(wc -c < "$OUT_PATH") bytes, kernel $KVER, $(wc -l < "$STAGE/etc/modules.load") modules)"