#!/usr/bin/env bash
# Run without publishing credentials. Packages Linux (x64 and arm64), macOS, and
# Windows binaries, npm tarball, AUR PKGBUILD/.SRCINFO, Homebrew formula, and
# install.sh, then tests the Linux x64 and npm packages offline.
set -euo pipefail
v=${VERSION:?}
[[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+(-dev-[0-9]+)?$ ]]
head=$(git rev-parse HEAD)
blood=$(scripts/blood-version)
registry=${THORN_REGISTRY:-"$PWD/../thorn-packages"}
[[ -z $(git -C "$registry" status --porcelain) ]] || { echo "registry $registry has local changes" >&2; exit 1; }
revision=$(git -C "$registry" rev-parse HEAD)

built() {
  local file=$1 record=$2
  [[ -f $record ]] || { echo "missing $record" >&2; exit 1; }
  grep -qx "sha256 $(sha256sum < "$file" | cut -d' ' -f1)" "$record" &&
    grep -qx "thorn $head" "$record" &&
    grep -qx "registry $revision" "$record" &&
    grep -Eq "^blood (imported )?blood ${blood//./\\.} " "$record" &&
    strings -a -n 20 "$file" | grep -x "thorn-commit:$head" >/dev/null ||
    { echo "$file failed build record verification" >&2; exit 1; }
}

built staging/thorn-linux-x64 staging/thorn-linux-x64.build
built staging/thorn-linux-arm64 staging/thorn-linux-arm64.build
built staging/thorn-macos-arm64 staging/thorn-macos-arm64.build
built staging/thorn-windows-x64.exe staging/thorn-windows-x64.exe.build
file staging/thorn-linux-arm64 | grep 'ELF 64-bit LSB executable, ARM aarch64' >/dev/null
! readelf -l staging/thorn-linux-arm64 | grep -q INTERP
file staging/thorn-macos-arm64 | grep 'Mach-O 64-bit arm64' >/dev/null
file staging/thorn-windows-x64.exe | grep 'PE32+ executable.*x86-64' >/dev/null

dest=$PWD/dist
rm -rf "$dest"
mkdir -p "$dest" .cache
stage=$(mktemp -d "$PWD/.cache/dist.XXXXXXXX")
trap 'chmod -R u+w "$stage"; rm -rf "$stage"' EXIT

name=thorn-$v-linux-x64
app=$stage/$name
mkdir -p "$app"
install -m755 staging/thorn-linux-x64 "$app/thorn"
install -m755 staging/thorn-linux-x64 "$dest/thorn-linux-x64"
install -m644 staging/thorn-linux-x64.build "$dest/thorn-linux-x64.build"
install -m644 README.md DOGFOOD.md UPGRADE.md MACOS.md WINDOWS.md THIRD_PARTY.md "$app/"

export THORN_HOME="$stage/home" THORN_OFFLINE=1
unset THORN_REGISTRY
[[ $("$app/thorn" --version) == "thorn $v" ]]
"$app/thorn" versions node | grep -Fx 22.14.0 >/dev/null
tar -C "$stage" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf - "$name" | gzip -n -9 > "$dest/$name.tar.gz"

cat > "$app/package.json" <<JSON
{
  "name":"@anomaly/thorn",
  "version":"$v",
  "description":"A package manager and build system with JavaScript recipes for Linux x86-64",
  "repository":{"type":"git","url":"git+https://github.com/anomalyco/thorn.git"},
  "bin":{"thorn":"thorn"},
  "os":["linux"],
  "cpu":["x64"],
  "publishConfig":{"access":"public"}
}
JSON
(cd "$app" && npm pack --ignore-scripts --quiet --pack-destination "$dest")
npm install --prefix "$stage/npm" --offline --no-fund --no-audit --ignore-scripts "$dest/anomaly-thorn-$v.tgz" >/dev/null
"$stage/npm/node_modules/.bin/thorn" versions ripgrep | grep -Fx 16.0.0 >/dev/null
[[ $("$stage/npm/node_modules/.bin/thorn" --version) == "thorn $v" ]]
echo 'export default thorn.build({ name: "probe", script: "echo ok > $out/probe" })' > "$stage/probe.js"
[[ $(cat "$("$stage/npm/node_modules/.bin/thorn" build "$stage/probe.js")/probe") == ok ]]

linux_bin_sha=$(sha256sum < "$dest/thorn-linux-x64" | cut -d' ' -f1)
sha=$(sha256sum < "$dest/$name.tar.gz" | cut -d' ' -f1)
url=https://github.com/anomalyco/thorn/releases/download/v$v/$name.tar.gz

arm=thorn-$v-linux-arm64
mkdir -p "$stage/$arm"
install -m755 staging/thorn-linux-arm64 "$dest/thorn-linux-arm64"
install -m644 staging/thorn-linux-arm64.build "$dest/thorn-linux-arm64.build"
install -m755 staging/thorn-linux-arm64 "$stage/$arm/thorn"
install -m644 README.md DOGFOOD.md UPGRADE.md MACOS.md WINDOWS.md THIRD_PARTY.md "$stage/$arm/"
tar -C "$stage" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf - "$arm" | gzip -n -9 > "$dest/$arm.tar.gz"
arm_bin_sha=$(sha256sum < "$dest/thorn-linux-arm64" | cut -d' ' -f1)
armsha=$(sha256sum < "$dest/$arm.tar.gz" | cut -d' ' -f1)
armurl=https://github.com/anomalyco/thorn/releases/download/v$v/$arm.tar.gz

pkgver=${v//-/.}

cat > "$dest/PKGBUILD" <<PKG
# Maintainer: Anomaly <releases@anoma.ly>
pkgname=thorn-cli-bin
pkgver=$pkgver
pkgrel=1
pkgdesc='Package manager and build system with JavaScript recipes'
arch=('x86_64' 'aarch64')
url='https://github.com/anomalyco/thorn'
license=('LicenseRef-proprietary')
provides=("thorn=\$pkgver")
conflicts=('thorn')
options=('!strip' '!debug')
source_x86_64=('$url')
sha256sums_x86_64=('$sha')
source_aarch64=('$armurl')
sha256sums_aarch64=('$armsha')

package() {
    local dir="$name"
    [[ \$CARCH == aarch64 ]] && dir="$arm"
    install -Dm755 "\$dir/thorn" "\$pkgdir/usr/bin/thorn"
    install -Dm644 "\$dir/THIRD_PARTY.md" "\$pkgdir/usr/share/licenses/thorn-cli-bin/THIRD_PARTY.md"
}
PKG
cat > "$dest/thorn-cli-bin.SRCINFO" <<SRCINFO
pkgbase = thorn-cli-bin
	pkgdesc = Package manager and build system with JavaScript recipes
	pkgver = $pkgver
	pkgrel = 1
	url = https://github.com/anomalyco/thorn
	arch = x86_64
	arch = aarch64
	license = LicenseRef-proprietary
	provides = thorn=$pkgver
	conflicts = thorn
	options = !strip
	options = !debug
	source_x86_64 = $url
	sha256sums_x86_64 = $sha
	source_aarch64 = $armurl
	sha256sums_aarch64 = $armsha

pkgname = thorn-cli-bin
SRCINFO

mac=thorn-$v-macos-arm64
mkdir -p "$stage/$mac"
install -m755 staging/thorn-macos-arm64 "$dest/thorn-macos-arm64"
install -m644 staging/thorn-macos-arm64.build "$dest/thorn-macos-arm64.build"
install -m755 staging/thorn-macos-arm64 "$stage/$mac/thorn"
install -m644 README.md DOGFOOD.md UPGRADE.md MACOS.md WINDOWS.md THIRD_PARTY.md "$stage/$mac/"
tar -C "$stage" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf - "$mac" | gzip -n -9 > "$dest/$mac.tar.gz"
mac_bin_sha=$(sha256sum < "$dest/thorn-macos-arm64" | cut -d' ' -f1)
macsha=$(sha256sum < "$dest/$mac.tar.gz" | cut -d' ' -f1)
macurl=https://github.com/anomalyco/thorn/releases/download/v$v/$mac.tar.gz

win=thorn-$v-windows-x64
mkdir -p "$stage/$win"
install -m755 staging/thorn-windows-x64.exe "$dest/thorn-windows-x64.exe"
install -m644 staging/thorn-windows-x64.exe.build "$dest/thorn-windows-x64.exe.build"
install -m755 staging/thorn-windows-x64.exe "$stage/$win/thorn.exe"
install -m644 README.md DOGFOOD.md UPGRADE.md WINDOWS.md THIRD_PARTY.md "$stage/$win/"
python3 - "$stage" "$win" "$dest/$win.zip" <<'PY'
import os, sys, zipfile
stage, folder, out = sys.argv[1:]
root = os.path.join(stage, folder)
with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    for entry in sorted(os.listdir(root)):
        path = os.path.join(root, entry)
        info = zipfile.ZipInfo(f"{folder}/{entry}", date_time=(1980, 1, 1, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        info.external_attr = (0o100755 if entry.endswith(".exe") else 0o100644) << 16
        with open(path, "rb") as f:
            zf.writestr(info, f.read())
PY

sed -e "s/@VERSION@/$v/g" -e "s/@LINUX@/$linux_bin_sha/" \
  -e "s/@LINUX_ARM64@/$arm_bin_sha/" \
  -e "s/@MACOS@/$mac_bin_sha/" scripts/install.sh > "$dest/install.sh"
bash -n "$dest/install.sh"

cat > "$dest/thorn.rb" <<RB
class Thorn < Formula
  desc "Package manager and build system with JavaScript recipes"
  homepage "https://github.com/anomalyco/thorn"
  version "$v"

  on_macos do
    depends_on arch: :arm64
    depends_on macos: :tahoe
    url "$macurl"
    sha256 "$macsha"
  end

  on_linux do
    on_intel do
      url "$url"
      sha256 "$sha"
    end
    on_arm do
      url "$armurl"
      sha256 "$armsha"
    end
  end

  def install
    bin.install "thorn"
  end

  test do
    assert_equal "thorn #{version}", shell_output("#{bin}/thorn --version").strip
    assert_match "16.0.0", shell_output("#{bin}/thorn versions ripgrep")
  end
end
RB
ruby -c "$dest/thorn.rb" >/dev/null
(cd "$dest" && sha256sum -- * > "$stage/SHA256SUMS" && mv "$stage/SHA256SUMS" .)