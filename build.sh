#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.local/blood:$PATH"
blood=${BLOOD:-blood}
pin=b0457eb710dd5cb78836fdbbce3c3bd837646437
mkdir -p bin .cache
repo=${PSYCHOSCRIPT_REPO:-../psychoscript}
if ! git -C "$repo" cat-file -e "$pin^{commit}" 2>/dev/null; then
  repo=.cache/psychoscript.git
  [[ -d "$repo" ]] || git init -q --bare "$repo"
  git -C "$repo" fetch -q --depth=1 https://github.com/anomalyco/psychoscript.git "$pin"
fi
git -C "$repo" archive "$pin" blood/psychoscript blood/pkg/regex | tar xf - --strip-components=1
"$blood" load .
"$blood" build thorn.main -o bin/thorn-engine
version=0.1.0
case $(uname -sm) in
  "Linux x86_64") host=linux-x64; sum=e516ec7fc9d4675de8ebc45266118bdedaaf3a9a6165f8f57dcf52bb4039727b ;;
  *) echo "Linux x86-64 required for the current Arch seed" >&2; exit 1 ;;
esac
if [[ ! -s .cache/casket.tgz ]] || ! echo "$sum  .cache/casket.tgz" | sha256sum -c --status; then
  curl -qfsSL --proto '=https' "https://anoma.ly/release/casket/files/$sum/casket-$version-$host.tar.gz" -o .cache/casket.tgz
fi
echo "$sum  .cache/casket.tgz" | sha256sum -c --status
tar xzf .cache/casket.tgz -C bin casket
if [[ ! -s .cache/seed/base.id ]];then scripts/seed;fi
