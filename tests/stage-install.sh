#!/usr/bin/env bash
# stage_install flattens a staged prefix into $out, including dotfiles.
set -euo pipefail
cd "$(dirname "$0")/.."
cli=${THORN_BIN:-"$PWD/bin/thorn"}
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/stage-install.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
source tests/lib.sh
export THORN_HOME=$tmp/home THORN_OFFLINE=1
mkdir -p "$tmp/project"
cat > "$tmp/project/package.js" <<'JS'
export default thorn.build({
  name: "staged",
  version: "1.0.0",
  script: `
    cat > install.sh <<'SH'
#!/bin/sh
mkdir -p "$DESTDIR/usr/local/bin" "$DESTDIR/usr/local/share/tool/.config"
printf '#!/bin/sh\\necho tool\\n' > "$DESTDIR/usr/local/bin/tool"
chmod +x "$DESTDIR/usr/local/bin/tool"
printf 'visible\\n' > "$DESTDIR/usr/local/share/tool/data"
printf 'hidden\\n' > "$DESTDIR/usr/local/.dotfile"
printf 'nested\\n' > "$DESTDIR/usr/local/share/tool/.config/setting"
SH
    chmod +x install.sh
    stage_install /usr/local ./install.sh
    test -x "$out/bin/tool"
    test "$(cat "$out/share/tool/data")" = visible
    test "$(cat "$out/.dotfile")" = hidden
    test "$(cat "$out/share/tool/.config/setting")" = nested
    test ! -e "$out/usr"
    stage_install /usr sh -c 'mkdir -p "$DESTDIR/usr/bin" "$DESTDIR/usr/etc" "$DESTDIR/usr/share/tool"; printf "second\\n" > "$DESTDIR/usr/bin/two"; printf "conf\\n" > "$DESTDIR/usr/etc/.conf"; printf "second-hidden\\n" > "$DESTDIR/usr/share/tool/.second"'
    test -x "$out/bin/tool"
    test -f "$out/bin/two"
    test "$(cat "$out/bin/two")" = second
    test "$(cat "$out/etc/.conf")" = conf
    test "$(cat "$out/share/tool/.second")" = second-hidden
    test ! -e "$out/usr"
    echo ok > "$out/result"
  `,
})
JS
out=$("$cli" build "$tmp/project/package.js")
[[ $(cat "$out/result") == ok ]]
echo 'stage_install passed'