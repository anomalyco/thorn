#!/usr/bin/env bash
# Release template: scripts/release substitutes the version and executable digests.
# The digest only proves the download matches this script, which comes from the
# same GitHub release over HTTPS. The Ed25519 signatures protect `thorn upgrade`.
set -euo pipefail
umask 077
die() { echo "$*" >&2; exit 1; }
case "$(uname -sm)" in
  "Linux x86_64") platform=linux-x64; hash=@LINUX@; digest=(sha256sum) ;;
  "Linux aarch64") platform=linux-arm64; hash=@LINUX_ARM64@; digest=(sha256sum) ;;
  "Darwin arm64") platform=macos-arm64; hash=@MACOS@; digest=(shasum -a 256) ;;
  *) die "Thorn requires Linux x86-64, Linux arm64, or Apple Silicon." ;;
esac
if [[ $platform == macos-arm64 && $(sw_vers -productVersion | cut -d. -f1) -lt 26 ]]; then
  die "Thorn requires macOS 26 or newer."
fi
root=$HOME/.local/share/thorn-cli
link=$HOME/.local/bin/thorn
mkdir -p "$root" "$HOME/.local/bin"
root=$(cd "$root" && pwd -P)
[[ ! $root =~ [[:cntrl:]] ]] || die "Invalid installation path."
if [[ (-e $link || -L $link) && $(readlink "$link" || :) != "$root/thorn" ]]; then
  die "Another installation exists at $link. Move it before installing Thorn."
fi
chmod 700 "$root"
# thorn upgrade holds the same lock on the directory.
if command -v flock >/dev/null; then
  exec 9<"$root"
  flock -n 9 || die "Thorn is being installed or upgraded in $root. Try again."
fi
if [[ -e $root/thorn && ! -f $root/install.json ]]; then
  die "Unmanaged executable at $root/thorn."
fi
stage=$(mktemp -d "$root/.install.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
curl -fsSL --proto '=https' --proto-redir '=https' \
  "https://github.com/anomalyco/thorn/releases/download/v@VERSION@/thorn-$platform" -o "$stage/thorn" ||
  die "Could not download Thorn @VERSION@."
actual=$("${digest[@]}" < "$stage/thorn")
[[ ${actual%% *} == "$hash" ]] || die "Invalid Thorn download: expected SHA-256 $hash."
chmod 755 "$stage/thorn"
version=$("$stage/thorn" --version 2>&1 || :)
[[ $version == "thorn @VERSION@" ]] || die "Downloaded Thorn failed its version check: $version"
escaped=${root//\\/\\\\}
escaped=${escaped//\"/\\\"}
printf '{"app":"thorn","artifact":"cli","channel":"stable","method":"direct","root":"%s"}\n' "$escaped" > "$stage/install.json"
# The receipt goes first: a receipt without an executable can be reinstalled over.
mv -f "$stage/install.json" "$root/install.json"
mv -f "$stage/thorn" "$root/thorn"
if [[ ! -L $link ]]; then ln -s "$root/thorn" "$link"; fi
"$link" --version
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) echo 'Add to your shell profile: export PATH="$HOME/.local/bin:$PATH"' ;;
esac
