#!/usr/bin/env bash
# Maintainer build. Only the final executable is installed.
set -euo pipefail
cd "$(dirname "$0")"
# A Mac build can link IR emitted on Linux, without Blood or a Git checkout.
imported=${THORN_MACOS_IR:-}
if [[ -z $imported ]]; then source scripts/blood; fi
host=$(uname -sm)
case $host in
  'Linux x86_64'|'Linux aarch64') sha=(sha256sum) ;;
  'Darwin arm64') sha=(shasum -a 256); export THORN_DARWIN=1 THORN_OPT="$(brew --prefix)/opt" ;;
  *) echo "unsupported build host: $host" >&2; exit 1 ;;
esac
mkdir -p bin .cache/link
if [[ -n $imported ]]; then
  commit=$(<"$imported/THORN_COMMIT")
  blood_version="imported $(<"$imported/BLOOD_VERSION")"
else
  commit=$(git rev-parse HEAD)
  [[ -z $(git status --porcelain) ]] || commit+=-dirty
fi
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
deps() {
  checkout psychoscript 430022e57b26604c9ea329e3c05abd0f8b3e83ba "${PSYCHOSCRIPT_REPO:-../psychoscript}" blood/psychoscript | tar xf - --strip-components=1
  ./psychoscript/deps.sh
  mkdir -p pkg/casket
  checkout casket ab444a57ded3265a553c52e5222f91f27db15c7e ../casket lib | tar xf - -C pkg/casket --strip-components=1
}
prepare() {
  deps
  "$blood" load .
}
if [[ ${1:-} == --emit-macos-ir ]]; then
  prepare
  "$blood" build thorn_cli.main --target aarch64-apple-darwin --emit-ir -o "${2:?expected IR directory}"
  echo "$commit" > "$2/THORN_COMMIT"
  echo "$blood_version" > "$2/BLOOD_VERSION"
  exit
fi
if [[ ${1:-} == --emit-windows-ir ]]; then
  prepare
  "$blood" build thorn_cli.main --target x86_64-pc-windows-msvc --emit-ir -o "${2:?expected IR directory}"
  echo "$commit" > "$2/THORN_COMMIT"
  echo "$blood_version" > "$2/BLOOD_VERSION"
  exit
fi

scripts/native
registry=${THORN_REGISTRY:-"$PWD/../thorn-packages"}
[[ -s $registry/.index/node.json ]] || { echo 'run ./registry index in thorn-packages first' >&2;exit 1; }
# Only immutable runtime data, never registry-side discovery programs.
stage=$(mktemp -d "$PWD/.cache/embedded.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage"/{registry,bin}
cp src/prelude.js "$stage/"
install -m755 scripts/stage_install "$stage/bin/stage_install"
registry_revision=dirty
if [[ -e $registry/.git && -z $(git -C "$registry" status --porcelain) ]]; then
  registry_revision=$(git -C "$registry" rev-parse HEAD)
  echo "$registry_revision" > "$stage/registry/.revision"
  git -C "$registry" show -s --format=%ct HEAD > "$stage/registry/.revision-time"
fi
mkdir -p "$stage/licenses"
cp .cache/native/usr/share/doc/ca-certificates/copyright "$stage/licenses/ca-certificates"
cp .cache/libgit2-1.9.2/COPYING "$stage/licenses/libgit2"
cp .cache/libarchive-3.8.2/COPYING "$stage/licenses/libarchive"
cp .cache/curl-8.17.0/COPYING "$stage/licenses/curl"
for f in "$registry"/*/*.js "$registry"/*/package.json "$registry"/.index/*.json;do
  [[ -f $f && $f != */resolve.js ]] || continue
  dest="$stage/registry/${f#"$registry"/}"
  mkdir -p "${dest%/*}"
  install -m644 "$f" "$dest"
done
cat .cache/native/usr/share/ca-certificates/mozilla/*.crt > "$stage/ca.pem"
if [[ $host == 'Darwin arm64' ]]; then
  source scripts/macos
else
  for pkg in bash-static busybox-static; do
    cp ".cache/native/usr/share/doc/$pkg/copyright" "$stage/licenses/$pkg"
  done
  cp .cache/native/usr/share/common-licenses/GPL-{2,3} "$stage/licenses/"
  cp .cache/native/bin/bash-static "$stage/bin/bash"
  cp .cache/native/bin/busybox "$stage/bin/busybox"
  ln -s bash "$stage/bin/sh"
  for cmd in awk basename cat chmod chown cmp cp cut date dd diff dirname echo env expr false find grep gzip head id ln ls mkdir mktemp mv od printf pwd readlink realpath rm rmdir sed seq sha256sum sleep sort tail tar tee test touch tr true uname uniq wc which xargs;do
    ln -s busybox "$stage/bin/$cmd"
  done
  tar -C "$stage" --sort=name --owner=0 --group=0 --numeric-owner --mtime=@0 -cf - . | gzip -n -9 > .cache/runtime.tgz
fi
export THORN_BUILD=$PWD
THORN_CC=$(command -v clang) || { echo 'clang required' >&2; exit 1; }
export THORN_CC
case $host in
  'Linux x86_64') multiarch=x86_64-linux-gnu ;;
  'Linux aarch64') multiarch=aarch64-linux-gnu ;;
  *) multiarch= ;;
esac
cflags=(-std=gnu11 -Os -ffunction-sections -fdata-sections -I.cache/native/usr/include -I.cache/libarchive-3.8.2/libarchive -I.cache/curl-8.17.0/include -I.cache/libgit2-1.9.2/include)
if [[ $host == 'Darwin arm64' ]]; then
  export THORN_LIB=$PWD/.cache/native/usr/lib
  cflags+=(-I"$THORN_OPT/openssl@3/include")
else
  export THORN_LIB=$PWD/.cache/native/usr/lib/$multiarch
  cflags+=(-I".cache/native/usr/include/$multiarch")
fi
host_obj=.cache/host.o
if [[ ${1:-} == --library ]]; then host_obj=.cache/library.o; else cflags+=(-DTHORN_CLI);fi
"$THORN_CC" "${cflags[@]}" -DTHORN_VERSION=\"${THORN_VERSION:-$(<VERSION)}\" -DTHORN_COMMIT=\"$commit\" -DTHORN_ASSETS=\"$("${sha[@]}" .cache/runtime.tgz |cut -d' ' -f1)\" -c native/host.c -o "$host_obj"
"$THORN_CC" -c native/assets.S -o .cache/assets.o
# A local SDK for other Blood workspaces. Do not ship the compiler inputs.
if [[ ${1:-} == --library ]]; then
  [[ $# == 2 && ! -e $2 ]] || { echo "expected a new SDK directory" >&2; exit 1; }
  deps
  mkdir -p "$2"
  sdk=$(cd "$2" && pwd)
  mkdir -p "$sdk/.cache/link" "$sdk/lib"
  cp -R src pkg psychoscript "$sdk/"
  # Staged package batch hints are relative to their original workspace root.
  for pkgfile in pkg/*/package.blood; do
    sed '/^    batches: \[/,/^    \]/d' "$pkgfile" > "$sdk/$pkgfile"
  done
  cp .cache/assets.o "$sdk/.cache/"
  cp "$host_obj" "$sdk/.cache/host.o"
  cp scripts/{link,build-app} "$sdk/"
  echo "$blood_expected" > "$sdk/BLOOD_VERSION"
  echo "$blood" > "$sdk/BLOOD"
  cp "$THORN_LIB"/lib{git2,curl,archive}.a "$sdk/lib/"
  if [[ $host == 'Linux x86_64' || $host == 'Linux aarch64' ]]; then
    cp "$THORN_LIB"/lib{ssl,crypto,z,lzma,zstd,bz2}.a "$sdk/lib/"
    for cc in clang clang-{16..26};do ln -s "../../link" "$sdk/.cache/link/$cc";done
  fi
  exit
fi
if [[ $host == 'Darwin arm64' ]]; then
  link_macos
else
  # Blood probes a versioned clang for linking. Use the driver for the final static link.
  for cc in clang clang-{16..26};do ln -sf "$PWD/scripts/link" ".cache/link/$cc";done
  prepare
  PATH="$PWD/.cache/link:$PATH" B2_DIRECT_LD=0 "$blood" build thorn_cli.main -o bin/thorn
  if readelf -l bin/thorn | grep -q INTERP; then echo 'expected a static executable' >&2;exit 1;fi
fi
# scripts/release checks this record against the binary and the tagged source.
{
  echo "sha256 $("${sha[@]}" bin/thorn | cut -d' ' -f1)"
  echo "thorn $commit"
  echo "registry $registry_revision"
  echo "blood $blood_version"
  echo "native $(cat .cache/native/ready)"
  if [[ $host == 'Darwin arm64' ]]; then brew list --versions openssl@3 xz zstd | sed 's/^/brew /'; fi
} > bin/thorn.build
