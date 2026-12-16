#!/usr/bin/env bash
# Release template: scripts/release substitutes the signed executable digests.
set -euo pipefail
umask 077
case "$(uname -sm)" in
  "Linux x86_64") platform=linux-x64; hash=@LINUX@; digest=(sha256sum) ;;
  "Darwin arm64") platform=macos-arm64; hash=@MACOS@; digest=(shasum -a 256) ;;
  *) echo "Thorn requires Linux x86-64 or Apple Silicon." >&2; exit 1 ;;
esac
if [[ $platform == macos-arm64 && $(sw_vers -productVersion | cut -d. -f1) -lt 26 ]]; then
  echo "Thorn requires macOS 26 or newer." >&2
  exit 1
fi
root=$HOME/.local/share/thorn-cli
link=$HOME/.local/bin/thorn
mkdir -p "$root" "$HOME/.local/bin"
root=$(cd "$root" && pwd -P)
if [[ (-e $link || -L $link) && $(readlink "$link" || :) != "$root/thorn" ]]; then
  echo "Another installation exists at $link. Move it before installing Thorn." >&2
  exit 1
fi
if [[ -e $root/thorn && ! -f $root/install.json ]]; then
  echo "Unmanaged executable at $root/thorn." >&2
  exit 1
fi
chmod 700 "$root"
stage=$(mktemp -d "$root/.install.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
curl -fsSL --proto '=https' --proto-redir '=https' \
  "https://github.com/anomalyco/thorn/releases/download/v@VERSION@/thorn-$platform" -o "$stage/thorn"
actual=$("${digest[@]}" < "$stage/thorn")
[[ ${actual%% *} == "$hash" ]] || { echo "Invalid Thorn download." >&2; exit 1; }
chmod 755 "$stage/thorn"
[[ $("$stage/thorn" --version) == "thorn @VERSION@" ]]
[[ ! $root =~ [[:cntrl:]] ]] || { echo "Invalid installation path." >&2; exit 1; }
escaped=${root//\\/\\\\}
escaped=${escaped//\"/\\\"}
printf '{"app":"thorn","artifact":"cli","channel":"stable","method":"direct","root":"%s"}\n' "$escaped" > "$stage/install.json"
mv -f "$stage/install.json" "$root/install.json"
mv -f "$stage/thorn" "$root/thorn"
if [[ ! -L $link ]]; then ln -s "$root/thorn" "$link"; fi
"$link" --version
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) echo 'Add to your shell profile: export PATH="$HOME/.local/bin:$PATH"' ;;
esac
