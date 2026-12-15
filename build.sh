#!/usr/bin/env bash
# Maintainer build. Only the final, statically linked ELF is installed.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.local/blood:$PATH"
blood=${BLOOD:-blood}
[[ $(uname -sm) == 'Linux x86_64' ]] || { echo 'build on Linux x86-64' >&2; exit 1; }
mkdir -p bin .cache/link
checkout() {
  local name=$1 pin=$2 local_repo=$3
  shift 3
  if ! git -C "$local_repo" cat-file -e "$pin^{commit}" 2>/dev/null; then
    local_repo=.cache/$name.git
    [[ -d $local_repo ]] || git init -q --bare "$local_repo"
    git -C "$local_repo" cat-file -e "$pin^{commit}" 2>/dev/null ||
      git -C "$local_repo" fetch -q --depth=1 "https://github.com/anomalyco/$name.git" "$pin"
  fi
  git -C "$local_repo" archive "$pin" "$@"
}
checkout psychoscript b0457eb710dd5cb78836fdbbce3c3bd837646437 "${PSYCHOSCRIPT_REPO:-../psychoscript}" blood/psychoscript blood/pkg/regex | tar xf - --strip-components=1
mkdir -p pkg/casket
checkout casket 2dc1267975c26dcd78a2da62bdadfa6eb940063d ../casket lib | tar xf - -C pkg/casket --strip-components=1

if [[ ! -e .cache/native/ready || scripts/native -nt .cache/native/ready || scripts/native.lock -nt .cache/native/ready ]];then scripts/native;fi
registry=${THORN_REGISTRY:-"$PWD/../thorn-packages"}
[[ -s $registry/.index/node.json ]] || { echo 'run ./registry index in thorn-packages first' >&2;exit 1; }
# Only immutable runtime data, never registry-side discovery programs.
stage=$(mktemp -d "$PWD/.cache/embedded.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage"/{registry,bin}
cp src/prelude.js "$stage/"
mkdir -p "$stage/licenses"
for pkg in bash-static busybox-static ca-certificates; do
  cp ".cache/native/usr/share/doc/$pkg/copyright" "$stage/licenses/$pkg"
done
cp .cache/native/usr/share/common-licenses/GPL-{2,3} "$stage/licenses/"
cp .cache/libgit2-1.9.2/COPYING "$stage/licenses/libgit2"
cp .cache/libarchive-3.8.2/COPYING "$stage/licenses/libarchive"
cp .cache/curl-8.17.0/COPYING "$stage/licenses/curl"
for f in "$registry"/*/*.js "$registry"/*/delegate.json "$registry"/.index/*.json;do
  [[ -f $f && $f != */resolve.js ]] || continue
  install -Dm644 "$f" "$stage/registry/${f#"$registry"/}"
done
cp .cache/native/bin/bash-static "$stage/bin/bash"
cp .cache/native/bin/busybox "$stage/bin/busybox"
ln -s bash "$stage/bin/sh"
for cmd in awk basename cat chmod chown cmp cp cut date dd diff dirname echo env expr false find grep gzip head id ln ls mkdir mktemp mv od printf pwd readlink realpath rm rmdir sed seq sha256sum sleep sort tail tar tee test touch tr true uname uniq wc which xargs;do
  ln -s busybox "$stage/bin/$cmd"
done
cat .cache/native/usr/share/ca-certificates/mozilla/*.crt > "$stage/ca.pem"
tar -C "$stage" --sort=name --owner=0 --group=0 --numeric-owner --mtime=@0 -cf - . | gzip -n -9 > .cache/runtime.tgz
export THORN_BUILD=$PWD
export THORN_CC=$(command -v clang)
export THORN_LIB=$PWD/.cache/native/usr/lib/x86_64-linux-gnu
cflags=(-std=gnu11 -Os -ffunction-sections -fdata-sections -I.cache/native/usr/include -I.cache/native/usr/include/x86_64-linux-gnu -I.cache/libarchive-3.8.2/libarchive -I.cache/curl-8.17.0/include -I.cache/libgit2-1.9.2/include)
"$THORN_CC" "${cflags[@]}" -DTHORN_VERSION=\"$(<VERSION)\" -DTHORN_ASSETS=\"$(sha256sum .cache/runtime.tgz |cut -d' ' -f1)\" -c native/host.c -o .cache/host.o
"$THORN_CC" -c native/assets.S -o .cache/assets.o
# Blood probes a versioned clang for linking. Use the driver for the final static link.
for cc in clang clang-{16..26};do ln -sf "$PWD/scripts/link" ".cache/link/$cc";done
"$blood" load .
PATH="$PWD/.cache/link:$PATH" B2_DIRECT_LD=0 "$blood" build thorn.main -o bin/thorn
if readelf -l bin/thorn | grep -q INTERP; then echo 'expected a static executable' >&2;exit 1;fi
