#!/usr/bin/env bash
# Repeatable deploy/update script for thorn-builder on an Apple Silicon macOS
# bare-metal builder host (e.g. mthr-builder-1001).
#
# Does NOT touch /etc/thorn-builder/env secrets or pf firewall rules.
#
# Usage: sudo ./cache/builder/bootstrap-darwin.sh [options]
#   --skip-pins    Keep existing /var/lib/thorn-builder/{bin/thorn,registry}
#   --no-restart   Install files without loading/restarting the LaunchDaemon
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "error: bootstrap-darwin.sh must run as root" >&2
  exit 1
fi

SKIP_PINS=0
NO_RESTART=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-pins) SKIP_PINS=1 ;;
    --no-restart) NO_RESTART=1 ;;
    *) echo "error: unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_CACHE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BASE="/var/lib/thorn-builder"
RELEASE_JSON="$REPO_CACHE_DIR/demand/image/release.json"
RELEASE_KEY="283b72400871191a76edd2680d03ce48df5969ae4259ab4494481694532f9441"
PLIST_DST="/Library/LaunchDaemons/com.anomaly.thorn-builder.plist"

command -v node >/dev/null || { echo "error: node is required (install via brew install node)" >&2; exit 1; }
command -v tart >/dev/null || { echo "error: tart is required (install via brew install cirruslabs/cli/tart)" >&2; exit 1; }

BUILDER_USER="thorn-builder"
id "$BUILDER_USER" >/dev/null 2>&1 || { echo "error: user $BUILDER_USER does not exist" >&2; exit 1; }
install -d -m 0750 -o root -g staff /etc/thorn-builder
install -d -m 0755 -o root -g wheel "$BASE"
install -d -m 0750 -o "$BUILDER_USER" -g staff "$BASE/work" "$BASE/store" "$BASE/tart"
install -d -m 0755 -o root -g wheel \
  "$BASE/bin" \
  "$BASE/builder/cache/builder" \
  "$BASE/builder/cache/demand/image"

install -m 0755 -o root -g wheel "$SCRIPT_DIR/builder.mjs" "$BASE/builder/cache/builder/builder.mjs"
install -m 0644 -o root -g wheel "$SCRIPT_DIR/vm.mjs" "$BASE/builder/cache/builder/vm.mjs"
install -m 0644 -o root -g wheel "$SCRIPT_DIR/vm-darwin.mjs" "$BASE/builder/cache/builder/vm-darwin.mjs"
install -m 0755 -o root -g wheel "$SCRIPT_DIR/darwin-guest-run.sh" "$BASE/builder/cache/builder/darwin-guest-run.sh"
install -m 0644 -o root -g wheel "$SCRIPT_DIR/com.anomaly.thorn-guest.plist" "$BASE/builder/cache/builder/com.anomaly.thorn-guest.plist"
install -m 0644 -o root -g wheel "$SCRIPT_DIR/com.anomaly.thorn-builder.plist" "$BASE/builder/cache/builder/com.anomaly.thorn-builder.plist"
install -m 0755 -o root -g wheel "$SCRIPT_DIR/bootstrap-darwin.sh" "$BASE/builder/cache/builder/bootstrap-darwin.sh"
install -m 0644 -o root -g wheel "$REPO_CACHE_DIR/demand/jobs.mjs" "$BASE/builder/cache/demand/jobs.mjs"
if [[ -f "$RELEASE_JSON" ]]; then
  install -m 0644 -o root -g wheel "$RELEASE_JSON" "$BASE/builder/cache/demand/image/release.json"
fi

if [[ "$SKIP_PINS" -eq 0 ]]; then
  if [[ ! -f "$RELEASE_JSON" ]]; then
    echo "error: missing $RELEASE_JSON (pass --skip-pins to keep existing pins)" >&2
    exit 1
  fi
  read -r VERSION EXPECTED_SHA REG_REV < <(
    node -e '
      const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
      const sha = r.binaries && r.binaries["darwin-arm64"];
      if (!sha) throw Error("release.json missing binaries.darwin-arm64");
      console.log(r.version, sha, r.registry);
    ' "$RELEASE_JSON"
  )

  cur_sha=""
  if [[ -f "$BASE/bin/thorn" ]]; then
    cur_sha="$(shasum -a 256 "$BASE/bin/thorn" | awk '{print $1}')"
  fi
  if [[ "$cur_sha" != "$EXPECTED_SHA" ]]; then
    echo "installing thorn v${VERSION} darwin-arm64 (${EXPECTED_SHA:0:12})..."
    tmp_bin="$(mktemp "$BASE/bin/.thorn.XXXXXX")"
    tmp_sig="${tmp_bin}.v2.sig"
    trap 'rm -f "$tmp_bin" "$tmp_sig"' EXIT
    url="https://github.com/anomalyco/thorn/releases/download/v${VERSION}/thorn-macos-arm64"
    curl -fsSL "$url" -o "$tmp_bin"
    curl -fsSL "${url}.v2.sig" -o "$tmp_sig"
    node -e '
      const { createHash, createPublicKey, verify } = require("crypto");
      const fs = require("fs");
      const [binPath, sigPath, version, expected, pubHex] = process.argv.slice(1);
      const bin = fs.readFileSync(binPath);
      const sig = fs.readFileSync(sigPath);
      const sha = createHash("sha256").update(bin).digest("hex");
      if (sha !== expected) throw Error(`sha256 mismatch: got ${sha}, expected ${expected}`);
      const key = createPublicKey({
        key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(pubHex, "hex")]),
        format: "der",
        type: "spki",
      });
      if (!verify(null, Buffer.from(`anomaly.thorn.stable.macos-artifact.v2\n${version}\n${sha}\n`), key, sig)) {
        throw Error("invalid Thorn release signature");
      }
    ' "$tmp_bin" "$tmp_sig" "$VERSION" "$EXPECTED_SHA" "$RELEASE_KEY"
    rm -f "$tmp_sig"
    chown root:wheel "$tmp_bin"
    chmod 0755 "$tmp_bin"
    mv -f "$tmp_bin" "$BASE/bin/thorn"
    trap - EXIT
  fi

  cur_rev="$(cat "$BASE/registry/.revision" 2>/dev/null || true)"
  if [[ "$cur_rev" != "$REG_REV" ]]; then
    echo "installing thorn-packages @ ${REG_REV:0:12}..."
    tmp_reg="$(mktemp -d "$BASE/.registry.XXXXXX")"
    curl -fsSL "https://github.com/anomalyco/thorn-packages/archive/${REG_REV}.tar.gz" \
      | tar -xzf - --strip-components=1 -C "$tmp_reg"
    printf '%s\n' "$REG_REV" > "$tmp_reg/.revision"
    chown -R root:wheel "$tmp_reg"
    chmod -R a+rX,go-w "$tmp_reg"
    rm -rf "$BASE/registry.old"
    if [[ -d "$BASE/registry" ]]; then mv "$BASE/registry" "$BASE/registry.old"; fi
    mv "$tmp_reg" "$BASE/registry"
    rm -rf "$BASE/registry.old"
  fi
fi

touch /var/log/thorn-builder.log
chown "$BUILDER_USER":staff /var/log/thorn-builder.log
chmod 0640 /var/log/thorn-builder.log
install -m 0644 -o root -g wheel "$SCRIPT_DIR/com.anomaly.thorn-builder.plist" "$PLIST_DST"

if [[ ! -f /etc/thorn-builder/env ]]; then
  echo "note: /etc/thorn-builder/env does not exist yet; create it (mode 0600, root:wheel)"
  echo "      with COORDINATOR_URL and BUILDER_TOKEN, then run: launchctl bootstrap system $PLIST_DST"
elif [[ "$NO_RESTART" -eq 0 ]]; then
  launchctl bootout system/com.anomaly.thorn-builder 2>/dev/null || true
  sleep 2
  launchctl bootstrap system "$PLIST_DST"
  launchctl kickstart -k system/com.anomaly.thorn-builder
  echo "com.anomaly.thorn-builder restarted (Tart VM mode)"
else
  echo "installed thorn-builder; skipped LaunchDaemon restart (--no-restart)"
fi
