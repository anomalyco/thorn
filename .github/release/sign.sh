#!/usr/bin/env bash
# Run in the privileged release environment with THORN_RELEASE_KEY from AWS
# Secrets Manager via with-secrets.sh. Never executes downloaded binaries.
. "$(dirname "$0")/lib.sh"

v=${VERSION:?}
channel=${CHANNEL:?}
[[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+(-dev-[0-9]+)?$ ]] || die "Invalid version $v"
[[ $channel == stable || $channel == dev ]] || die "Invalid channel $channel"
: "${THORN_RELEASE_KEY:?Set THORN_RELEASE_KEY via with-secrets.sh}"

expected_pub=283b72400871191a76edd2680d03ce48df5969ae4259ab4494481694532f9441
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
(umask 077 && printf '%s\n' "$THORN_RELEASE_KEY" > "$tmp/key.pem")
openssl pkey -in "$tmp/key.pem" -pubout -outform DER > "$tmp/public.der"
actual_pub=$(tail -c 32 "$tmp/public.der" | od -An -tx1 | tr -d ' \n')
[[ $actual_pub == "$expected_pub" ]] || die "Release signing key does not match pinned public key"

sign_file() {
  openssl pkeyutl -sign -rawin -inkey "$tmp/key.pem" -in "$tmp/message" -out "$1"
  openssl pkeyutl -verify -rawin -pubin -keyform DER -inkey "$tmp/public.der" -in "$tmp/message" -sigfile "$1" >/dev/null
}

for platform in linux-x64 linux-arm64 macos-arm64 windows-x64; do
  file="dist/thorn-$platform"
  [[ $platform == windows-* ]] && file+=".exe"
  [[ -f $file ]] || die "Missing $file"
  hash=$(sha256sum < "$file" | cut -d' ' -f1)
  printf 'anomaly.thorn.%s.%s-artifact.v2\n%s\n%s\n' "$channel" "${platform%-*}" "$v" "$hash" > "$tmp/message"
  sign_file "$file.v2.sig"
  # Only linux-x64 and macos-arm64 had pre-v2 clients that check v1 signatures.
  if [[ $channel == stable && ( $platform == linux-x64 || $platform == macos-arm64 ) ]]; then
    printf 'anomaly.thorn.%s-artifact.v1\n%s\n' "${platform%-*}" "$hash" > "$tmp/message"
    sign_file "$file.sig"
  fi
done

(cd dist && rm -f SHA256SUMS && sha256sum -- * > "$tmp/SHA256SUMS" && mv "$tmp/SHA256SUMS" .)