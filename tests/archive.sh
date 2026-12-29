#!/usr/bin/env bash
# Archive layouts extract exactly what tar would, and any colliding entry fails.
set -euo pipefail
cd "$(dirname "$0")/.."
cli=$PWD/bin/thorn
tmp=$(mktemp -d "$PWD/.cache/archive.XXXXXXXX")
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
cd "$tmp"
export HOME=$tmp THORN_HOME=$tmp/data THORN_OFFLINE=1
mkdir -p "$THORN_HOME/sources"
python3 - <<'PY'
import io, subprocess, tarfile
def tar(name, entries, mode="w"):
    with tarfile.open(name, mode) as t:
        for path, body in entries:
            info = tarfile.TarInfo(path)
            if body is None:
                info.type = tarfile.DIRTYPE
                t.addfile(info)
            else:
                info.size = len(body)
                t.addfile(info, io.BytesIO(body))
tar("dup.tar", [("top/a", b"FIRST"), ("top/a", b"SECOND")])
tar("tops.tar", [("top/a", b"one"), ("other/b", b"two")])
tar("good.tar", [("top/", None), ("top/bin/", None), ("top/bin/x", b"x"), ("top/bin/", None)])
tar("under.tar", [("pkg/a", b"a"), ("doc/b", b"b")])
for name, entries in [("good", [("./usr/bin/x", b"x"), ("./usr/share/doc/x", b"doc")]),
                      ("fold", [("./usr/bin/x", b"one"), ("./bin/x", b"two")])]:
    tar("data.tar.gz", entries, "w:gz")
    open("debian-binary", "w").write("2.0\n")
    subprocess.run(["ar", "rc", name + ".deb", "debian-binary", "data.tar.gz"], check=True)
PY
unpack() {
  local sum
  sum=$(sha256sum "$1" | cut -d' ' -f1)
  cp "$1" "$THORN_HOME/sources/$sum"
  echo "export default thorn.unpack({name:\"probe\",version:\"1.0.0\",platform:thorn.platform,archives:[{url:\"https://example.invalid/$1\",sha256:\"$sum\",prefix:\"$2\"}]})" > project.js
  "$cli" build
}
if unpack dup.tar "*" 2>err; then exit 1; fi
grep -q 'duplicate archive entry: a' err
if unpack tops.tar "*" 2>err; then exit 1; fi
grep -q 'more than one top-level directory' err
if unpack fold.deb deb 2>err; then exit 1; fi
grep -q 'duplicate archive entry: bin/x' err
path=$(unpack good.tar "*")
[[ $(cat "$path/bin/x") == x ]]
path=$(unpack under.tar pkg)
[[ $(cat "$path/a") == a && ! -e $path/b ]]
path=$(unpack good.deb deb)
[[ $(cat "$path/bin/x") == x && ! -e $path/share/doc ]]
echo 'archive layouts passed'
