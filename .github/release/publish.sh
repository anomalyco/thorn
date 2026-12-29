#!/usr/bin/env bash
. "$(dirname "$0")/lib.sh"

client="$RUNNER_TEMP/client.sh"
curl -fsS --retry 3 --max-time 60 https://anoma.ly/release/client.sh -o "$client"
echo "1bd87dd8ee6249d7d2ace5c407edd79b9e5d667814eae4b508d5b28c355c630c  $client" | sha256sum -c -

case "$1" in
  publish)
    targets=()
    for platform in linux-x64 linux-arm64 macos-arm64 windows-x64; do
      file="dist/thorn-$platform"
      [[ $platform == windows-* ]] && file+=".exe"
      targets+=(--target "$platform=$file" --target "$platform-sig-v2=$file.v2.sig")
      if [[ $CHANNEL == stable && ( $platform == linux-x64 || $platform == macos-arm64 ) ]]; then
        targets+=(--target "$platform-sig=$file.sig")
      fi
    done
    jq -n --arg channel "$CHANNEL" --arg version "$VERSION" \
      '{channel:$channel, version:$version, notes_url:("https://github.com/anomalyco/thorn/releases/tag/v"+$version), distributions:[{kind:"direct"}]}' \
      > "$RUNNER_TEMP/release.json"
    bash "$client" publish --app thorn --artifact cli \
      --release "$RUNNER_TEMP/release.json" --verify-downloads \
      --out "$RUNNER_TEMP/manifest.json" "${targets[@]}"
    ;;
  aur|npm|brew)
    entry=$(jq -cn --arg kind "$1" --arg version "$VERSION" --arg command "$2" \
      '{kind:$kind, version:$version, command:$command}')
    bash "$client" distribution --app thorn --artifact cli --channel stable --entry "$entry"
    ;;
  *) exit 2 ;;
esac