#!/usr/bin/env bash
# push-aur.sh <dir>: pushes the staged thorn-cli-bin PKGBUILD and thorn-cli-bin.SRCINFO
# (as .SRCINFO) to the AUR with AUR_SSH_PRIVATE_KEY.
. "$(dirname "$0")/lib.sh"

dir=$1
package=thorn-cli-bin
: "${AUR_SSH_PRIVATE_KEY:?Set AUR_SSH_PRIVATE_KEY to the AUR SSH private key}"
[ -f "$dir/PKGBUILD" ] || die "The staged package lacks PKGBUILD."
[ -f "$dir/thorn-cli-bin.SRCINFO" ] || die "The staged package lacks thorn-cli-bin.SRCINFO."
temporary=$(mktemp -d)
trap 'rm -rf "$temporary"' EXIT
(umask 077 && printf '%s\n' "$AUR_SSH_PRIVATE_KEY" > "$temporary/key")
# aur.archlinux.org's published ED25519 host key.
echo 'aur.archlinux.org ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEuBKrPzbawxA/k2g6NcyV5jmqwJ2s+zpgZGZ7tpLIcN' > "$temporary/known_hosts"
export GIT_SSH_COMMAND="ssh -i $temporary/key -o IdentitiesOnly=yes -o UserKnownHostsFile=$temporary/known_hosts -o StrictHostKeyChecking=yes"
version=$(sed -n 's/^pkgver=//p' "$dir/PKGBUILD")
git clone -q "ssh://aur@aur.archlinux.org/$package.git" "$temporary/aur"
cp "$dir/PKGBUILD" "$temporary/aur/PKGBUILD"
cp "$dir/thorn-cli-bin.SRCINFO" "$temporary/aur/.SRCINFO"
cd "$temporary/aur"
git add PKGBUILD .SRCINFO
if git diff --cached --quiet; then
  echo "The AUR already has $package $version." >&2
  exit 0
fi
git -c user.name='Anomaly release' -c user.email='releases@anoma.ly' commit -qm "Update to $version"
git push -q origin HEAD:master
echo "https://aur.archlinux.org/packages/$package"