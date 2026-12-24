#!/usr/bin/env bash
# Build a poison-proof, read-only ext4 warm-store image containing ONLY
# content-addressed source blobs (sources/<sha256>) whose SHA-256 digest
# matches their filename. Never copies .pin files, build outputs, or VM
# overlayfs upperdirs. Runs entirely in userspace (no mount, no sudo).
#
# Usage: build-store-image.sh <sources-dir> <output-store.img>
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

SRC_DIR="${1:-}"
OUT="${2:-}"
if [[ -z "$SRC_DIR" || -z "$OUT" ]]; then
  echo "usage: $0 <sources-dir> <output-store.img>" >&2
  exit 2
fi
if [[ ! -d "$SRC_DIR" ]]; then
  echo "error: sources directory not found: $SRC_DIR" >&2
  exit 1
fi
command -v mkfs.ext4 >/dev/null 2>&1 || { echo "error: mkfs.ext4 not found" >&2; exit 1; }

OUT_DIR="$(cd "$(dirname "$OUT")" && pwd)"
OUT_PATH="${OUT_DIR}/$(basename "$OUT")"
STAGE="$(mktemp -d "${OUT_DIR}/.store-img.XXXXXX")"
TMP_IMG="${STAGE}.img"
cleanup() {
  rm -rf "$STAGE" "$TMP_IMG"
}
trap cleanup EXIT

mkdir -p "$STAGE/sources"
count=0
skipped=0
for f in "$SRC_DIR"/*; do
  [[ -e "$f" ]] || continue
  name="$(basename "$f")"
  if [[ ! "$name" =~ ^[a-f0-9]{64}$ || ! -f "$f" || -L "$f" ]]; then
    skipped=$((skipped + 1))
    continue
  fi
  actual="$(sha256sum "$f" | awk '{print $1}')"
  if [[ "$actual" != "$name" ]]; then
    echo "warn: skipping corrupt source blob $name (got $actual)" >&2
    skipped=$((skipped + 1))
    continue
  fi
  if ! ln "$f" "$STAGE/sources/$name" 2>/dev/null; then
    cp "$f" "$STAGE/sources/$name"
  fi
  chmod 0644 "$STAGE/sources/$name"
  count=$((count + 1))
done

used_mb="$(du -sm "$STAGE" | awk '{print $1}')"
size_mb=$(( used_mb + (used_mb / 4) + 64 ))
mkfs.ext4 -q -F -O ^has_journal -E root_owner=0:0 -m 0 -d "$STAGE" "$TMP_IMG" "${size_mb}M"
chmod 0644 "$TMP_IMG"
mv -f "$TMP_IMG" "$OUT_PATH"
echo "wrote $OUT_PATH (${size_mb}M, ${count} verified sources, ${skipped} skipped)"