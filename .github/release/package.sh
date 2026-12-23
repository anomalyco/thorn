#!/usr/bin/env bash
# Run without publishing credentials. Packages Linux and macOS binaries, npm
# tarball, AUR PKGBUILD/.SRCINFO, Homebrew formula, and install.sh, then tests
# the Linux and npm packages offline.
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
built staging/thorn-macos-arm64 staging/thorn-macos-arm64.build
file staging/thorn-macos-arm64 | grep 'Mach-O 64-bit arm64' >/dev/null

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
install -m644 README.md DOGFOOD.md UPGRADE.md MACOS.md THIRD_PARTY.md "$app/"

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
pkgver=${v//-/.}

cat > "$dest/PKGBUILD" <<PKG
# Maintainer: Anomaly <releases@anoma.ly>
pkgname=thorn-cli-bin
pkgver=$pkgver
pkgrel=1
pkgdesc='Package manager and build system with JavaScript recipes'
arch=('x86_64')
url='https://github.com/anomalyco/thorn'
license=('LicenseRef-proprietary')
provides=("thorn=\$pkgver")
conflicts=('thorn')
options=('!strip' '!debug')
source=('$url')
sha256sums=('$sha')

package() {
    install -Dm755 "$name/thorn" "\$pkgdir/usr/bin/thorn"
    install -Dm644 "$name/THIRD_PARTY.md" "\$pkgdir/usr/share/licenses/thorn-cli-bin/THIRD_PARTY.md"
}
PKG
cat > "$dest/thorn-cli-bin.SRCINFO" <<SRCINFO
pkgbase = thorn-cli-bin
	pkgdesc = Package manager and build system with JavaScript recipes
	pkgver = $pkgver
	pkgrel = 1
	url = https://github.com/anomalyco/thorn
	arch = x86_64
	license = LicenseRef-proprietary
	provides = thorn=$pkgver
	conflicts = thorn
	options = !strip
	options = !debug
	source = $url
	sha256sums = $sha

pkgname = thorn-cli-bin
SRCINFO

mac=thorn-$v-macos-arm64
mkdir -p "$stage/$mac"
install -m755 staging/thorn-macos-arm64 "$dest/thorn-macos-arm64"
install -m644 staging/thorn-macos-arm64.build "$dest/thorn-macos-arm64.build"
install -m755 staging/thorn-macos-arm64 "$stage/$mac/thorn"
install -m644 README.md DOGFOOD.md UPGRADE.md MACOS.md THIRD_PARTY.md "$stage/$mac/"
tar -C "$stage" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf - "$mac" | gzip -n -9 > "$dest/$mac.tar.gz"
mac_bin_sha=$(sha256sum < "$dest/thorn-macos-arm64" | cut -d' ' -f1)
macsha=$(sha256sum < "$dest/$mac.tar.gz" | cut -d' ' -f1)
macurl=https://github.com/anomalyco/thorn/releases/download/v$v/$mac.tar.gz

sed -e "s/@VERSION@/$v/g" -e "s/@LINUX@/$linux_bin_sha/" \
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
    depends_on arch: :x86_64
    url "$url"
    sha256 "$sha"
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