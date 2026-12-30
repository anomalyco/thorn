#!/bin/sh
# Baked into the macOS Tart base VM at /usr/local/libexec/thorn-guest-run.sh
# and invoked once at boot by /Library/LaunchDaemons/com.anomaly.thorn-guest.plist.
#
# When booted WITHOUT a `job` VirtioFS share (e.g. while maintaining the base
# image), exits 0 immediately without shutting down the VM.
# When booted WITH a `job` share, runs `thorn plan` + `thorn pack` as an
# unprivileged user, writes a strict POSIX ustar archive `out.tar` into the
# `out` share, and powers off the VM.
set -u

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"

SHARE=""
MOUNT_DIR="/private/var/thorn-share"
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if [ -d "/Volumes/My Shared Files/job" ]; then
    SHARE="/Volumes/My Shared Files"
    break
  fi
  mkdir -p "$MOUNT_DIR"
  if /sbin/mount_virtiofs com.apple.virtio-file-system "$MOUNT_DIR" >/dev/null 2>&1; then
    if [ -d "$MOUNT_DIR/job" ]; then
      SHARE="$MOUNT_DIR"
      break
    fi
  fi
  if [ -d "$MOUNT_DIR/job" ]; then
    SHARE="$MOUNT_DIR"
    break
  fi
  sleep 1
done

if [ -z "$SHARE" ] || [ ! -f "$SHARE/job/spec" ]; then
  exit 0
fi

RO="$SHARE/ro"
JOB="$SHARE/job"
OUT_SHARE="$SHARE/out"
WORK="/private/var/thorn-work"
HOME_DIR="$WORK/home"
TMP_DIR="$WORK/tmp"
STAGE="$WORK/stage"
RAW_LOG="$WORK/raw.log"
GUEST_USER="${THORN_GUEST_USER:-admin}"

rm -rf "$WORK"
mkdir -p "$HOME_DIR" "$TMP_DIR" "$STAGE/pack"
: > "$RAW_LOG"

# Seed optional read-only warm store (sources/objects) into the ephemeral VM disk.
if [ -d "$SHARE/store" ]; then
  cp -R "$SHARE/store/." "$HOME_DIR/" 2>>"$RAW_LOG" || true
fi

# Copy thorn binary & registry locally so VirtioFS permissions/xattrs never interfere.
mkdir -p "$WORK/bin" "$WORK/registry"
cp "$RO/bin/thorn" "$WORK/bin/thorn"
chmod 0755 "$WORK/bin/thorn"
cp -R "$RO/registry/." "$WORK/registry/"

if id "$GUEST_USER" >/dev/null 2>&1; then
  chown -R "$GUEST_USER" "$HOME_DIR" "$TMP_DIR" "$STAGE"
else
  GUEST_USER=""
fi

flush_output() {
  status_msg="$1"
  printf '%s\n' "$status_msg" > "$STAGE/status"
  tail -c 262144 "$RAW_LOG" > "$STAGE/build.log" 2>/dev/null || : > "$STAGE/build.log"
  # Strict POSIX ustar without AppleDouble (._*), xattrs, or PAX headers.
  COPYFILE_DISABLE=1 /usr/bin/tar \
    --format=ustar \
    --no-xattrs \
    --no-mac-metadata \
    --no-acls \
    --no-fflags \
    -cf "$WORK/out.tar" \
    -C "$STAGE" . 2>/dev/null || \
  COPYFILE_DISABLE=1 /usr/bin/tar \
    --format=ustar \
    -cf "$WORK/out.tar" \
    -C "$STAGE" .
  cp "$WORK/out.tar" "$OUT_SHARE/out.tar.tmp"
  mv -f "$OUT_SHARE/out.tar.tmp" "$OUT_SHARE/out.tar"
  sync
}

shutdown_vm() {
  sync
  /sbin/shutdown -h now
  exit 0
}

fail_vm() {
  flush_output "$1"
  shutdown_vm
}

SPEC="$(cat "$JOB/spec" 2>/dev/null || true)"
EXPECTED_PLAN="$(cat "$JOB/plan" 2>/dev/null || true)"
CORES="$(cat "$JOB/cores" 2>/dev/null || echo 1)"
CACHE="$(cat "$JOB/cache" 2>/dev/null || echo 1)"
OFFLINE="$(cat "$JOB/offline" 2>/dev/null || echo 0)"
PLATFORM=""
if [ -f "$JOB/platform" ]; then
  PLATFORM="$(cat "$JOB/platform" 2>/dev/null || true)"
fi

if [ -z "$SPEC" ] || [ -z "$EXPECTED_PLAN" ]; then
  fail_vm "missing job spec or plan"
fi

# Wait briefly for outbound network (DHCP on vmnet) unless offline.
if [ "$OFFLINE" != "1" ]; then
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    if /sbin/route -n get default >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done
fi

run_thorn() {
  offline_arg=""
  if [ "$OFFLINE" = "1" ]; then
    offline_arg="THORN_OFFLINE=1"
  fi
  if [ -n "$GUEST_USER" ]; then
    # shellcheck disable=SC2086
    /usr/bin/sudo -n -u "$GUEST_USER" /usr/bin/env -i \
      PATH=/usr/bin:/bin:/usr/sbin:/sbin \
      HOME="$HOME_DIR" \
      TMPDIR="$TMP_DIR" \
      LC_ALL=en_US.UTF-8 \
      THORN_HOME="$HOME_DIR" \
      THORN_REGISTRY="$WORK/registry" \
      THORN_CORES="$CORES" \
      THORN_CACHE="$CACHE" \
      $offline_arg \
      "$WORK/bin/thorn" "$@"
  else
    # shellcheck disable=SC2086
    env -i \
      PATH=/usr/bin:/bin:/usr/sbin:/sbin \
      HOME="$HOME_DIR" \
      TMPDIR="$TMP_DIR" \
      LC_ALL=en_US.UTF-8 \
      THORN_HOME="$HOME_DIR" \
      THORN_REGISTRY="$WORK/registry" \
      THORN_CORES="$CORES" \
      THORN_CACHE="$CACHE" \
      $offline_arg \
      "$WORK/bin/thorn" "$@"
  fi
}

if [ -n "$PLATFORM" ]; then
  if run_thorn plan "$SPEC" --json --platform "$PLATFORM" > "$STAGE/plan.json" 2>> "$RAW_LOG"; then
    :
  else
    rc=$?
    fail_vm "plan exited $rc"
  fi
else
  if run_thorn plan "$SPEC" --json > "$STAGE/plan.json" 2>> "$RAW_LOG"; then
    :
  else
    rc=$?
    fail_vm "plan exited $rc"
  fi
fi

ACTUAL_PLAN="$(/usr/bin/shasum -a 256 "$STAGE/plan.json" | /usr/bin/awk '{print $1}')"
if [ "$ACTUAL_PLAN" != "$EXPECTED_PLAN" ]; then
  fail_vm "plan mismatch"
fi

if [ -n "$PLATFORM" ]; then
  if run_thorn pack "$STAGE/pack" "$SPEC" --platform "$PLATFORM" > "$STAGE/index" 2>> "$RAW_LOG"; then
    :
  else
    rc=$?
    fail_vm "pack exited $rc"
  fi
else
  if run_thorn pack "$STAGE/pack" "$SPEC" > "$STAGE/index" 2>> "$RAW_LOG"; then
    :
  else
    rc=$?
    fail_vm "pack exited $rc"
  fi
fi

flush_output "ok"
shutdown_vm
