#!/usr/bin/env bash
# Run after ./build.sh. Compile an isolated copy with a loopback origin and disposable trust roots.
set -euo pipefail
cd "$(dirname "$0")/.."
case $(uname -sm) in
  'Linux x86_64') export THORN_TEST_TARGET=linux-x64 ;;
  'Linux aarch64') export THORN_TEST_TARGET=linux-arm64 ;;
  *) echo 'skip: upgrade fixture requires Linux x64 or arm64'; exit 77 ;;
esac
mkdir -p .cache/upgrade-check
work=$(mktemp -d "$PWD/.cache/upgrade-check/test.XXXXXXXX")
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
cp -a src cli native workspace.blood VERSION scripts "$work/"
mkdir -p "$work"/{.cache/link,bin}
cp -a pkg psychoscript "$work/"
for path in .cache/{native,libarchive-*,curl-*,libgit2-*,runtime.tgz}; do
  ln -s "$PWD/$path" "$work/$path"
done
# Reuse the maintainer build's native compile and Blood link commands.
cat > "$work/link.sh" <<'SH'
host=$(uname -sm)
sha=(sha256sum)
commit=test registry_revision=test blood_version=test THORN_VERSION=
prepare() { "$blood" load .; }
SH
sed -n '/^export THORN_BUILD=/,$p' build.sh >> "$work/link.sh"
source scripts/blood
# Run the compiler from a copy: Blood rewrites permissions in its own std-store.
cp -a --reflink=auto "$(dirname "$(dirname "$blood")")" "$work/blood"
blood=$work/blood/bin/blood
export blood BLOOD=$blood
cd "$work"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
  -addext subjectAltName=IP:127.0.0.1 -keyout server.key -out server.crt 2>/dev/null
openssl genpkey -algorithm ed25519 -out signer.key
python3 - <<'PY'
import hashlib, http.server, json, os, re, shutil, ssl, subprocess, threading
from pathlib import Path

requests = []
files = {}
class Server(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        requests.append((self.path, self.headers["User-Agent"]))
        data = files.get(self.path)
        self.send_response(404 if data is None else 200)
        self.send_header("Content-Length", str(len(data or b"")))
        self.end_headers()
        if data is not None:
            self.wfile.write(data)
    def log_message(self, *args): pass

server = http.server.HTTPServer(("127.0.0.1", 0), Server)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain("server.crt", "server.key")
server.socket = ctx.wrap_socket(server.socket, server_side=True)
threading.Thread(target=server.serve_forever, daemon=True).start()

def replace(file, old, new):
    path = Path(file)
    text = path.read_text()
    assert text.count(old) == 1
    path.write_text(text.replace(old, new))

pub = subprocess.check_output(["openssl","pkey","-in","signer.key","-pubout","-outform","DER"])[-32:]
replace("src/upgrade.blood", re.search(r'let release_key = "[0-9a-f]{64}"', Path("src/upgrade.blood").read_text()).group(), 'let release_key = "' + pub.hex() + '"')
replace("native/upgrade.c", 'get(url, dst, NULL, &blob,', 'get(url, dst, "server.crt", NULL,')
replace("src/upgrade.blood", "https://anoma.ly", f"https://127.0.0.1:{server.server_port}")
subprocess.run(["bash","-eu","link.sh"], check=True)

root = Path("install").resolve()
root.mkdir(mode=0o700)
exe = root/"thorn"
shutil.copy("bin/thorn", exe)
original = exe.read_bytes()
Path("alias").symlink_to(exe)
env = {"HOME": str(root), "THORN_HOME": "invalid", "NO_PROXY":"*"}
def run(expect, *args, ok=False, offline=False):
    out = subprocess.run(["./alias", *args], env={**env,"THORN_OFFLINE":str(int(offline))}, text=True, capture_output=True)
    assert (out.returncode == 0) == ok and expect in out.stdout + out.stderr, out
    assert not list(root.glob(".upgrade-*"))

run("thorn upgrade", "upgrade", "--help", ok=True)
run("expected no arguments", "upgrade", "node")
run("offline", "upgrade", offline=True)
run("not a direct", "upgrade")
receipt = dict(app="thorn", artifact="cli", channel="stable", method="direct", root=str(root))
(root/"install.json").write_text(json.dumps(receipt))
root.chmod(0o777)
run("unsafe", "upgrade")
(root/"install.json").write_text(json.dumps(dict(receipt, root="/wrong")))
root.chmod(0o700)
run("invalid Thorn install receipt", "upgrade")
(root/"install.json").write_text(json.dumps(receipt))
run("thorn ", "--version", ok=True)
assert not requests

def target(data):
    sha = hashlib.sha256(data).hexdigest()
    url = f"/release/thorn/files/{sha}/thorn"
    files[url] = data
    return dict(url=url, sha256=sha, size=len(data))

plat = os.environ["THORN_TEST_TARGET"]
manifest = "/release/thorn/cli/stable.json"
def publish(binary, sequence=5, **extra):
    r = dict(version="9.0.0", rollout_percent=100, distributions=[dict(kind="direct")], targets={plat: binary})
    r.update(extra)
    files[manifest] = json.dumps(dict(schema=1, app="thorn", artifact="cli", channel="stable",
        sequence=sequence, published_at="2026-10-01T00:00:00Z", release=r)).encode()

def sign(text):
    Path("message").write_text(text)
    return subprocess.check_output(["openssl","pkeyutl","-sign","-rawin","-inkey","signer.key","-in","message"])

run("HTTP 404", "upgrade")
publish(target(original))
run("up to date", "upgrade", ok=True)
assert json.loads((root/"release.json").read_text())["sequence"] == 5
publish(target(original), sequence=4)
run("older than #5", "upgrade")
payload = b'#!/bin/sh\n[ "$1" = --version ] && echo thorn 9.0.0\n'
binary = target(payload)
publish(binary, rollout_percent=0)
(root/".rollout").write_text("corrupt")
run("not yet available", "upgrade", ok=True)
assert int((root/".rollout").read_text()) < 100
(root/".rollout").write_text("25")
publish(binary, rollout_percent=25)
run("not yet available", "upgrade", ok=True)
publish(dict(binary, url="https://invalid.example/other"))
run(f"invalid {plat} release target", "upgrade")
assert all(path == manifest for path, _ in requests)
publish(binary)
run(f"missing {plat}-sig-v2", "upgrade")
files[manifest] = files[manifest].replace(b'"stable"', b'"dev"')
run("unexpected", "upgrade")
def v2(version, channel="stable"):
    return target(sign(f"anomaly.thorn.{channel}.linux-artifact.v2\n{version}\n{binary['sha256']}\n"))
publish(binary, targets={plat:binary, f"{plat}-sig-v2":target(bytes(64))})
run("invalid Thorn release signature", "upgrade")
publish(binary, targets={plat:binary, f"{plat}-sig-v2":v2("9.0.0", "dev")})
run("invalid Thorn release signature", "upgrade")
publish(binary, targets={plat:binary, f"{plat}-sig-v2":v2("9.0.1")})
run("invalid Thorn release signature", "upgrade")
assert binary["url"] not in [path for path, _ in requests]
v1 = {plat:binary, f"{plat}-sig":target(sign("anomaly.thorn.linux-artifact.v1\n" + binary["sha256"] + "\n"))}
publish(binary, targets=v1)
run(f"missing {plat}-sig-v2", "upgrade")
publish(binary, targets=v1, version="0.0.1")
run("older than the installed", "upgrade")
run("version check", "upgrade", "--allow-downgrade")
targets = {plat:binary, f"{plat}-sig-v2":v2("9.0.0")}
publish(binary, targets=targets, revoked_versions=["9.0.0"])
run("revoked", "upgrade")
publish(binary, targets={plat:binary, f"{plat}-sig-v2":v2("9.0.1")}, version="9.0.1")
run("version check", "upgrade")
publish(binary, targets=targets, required=True, rollout_percent=0, sequence=7)
files[binary["url"]] = payload[:-1]
run("size", "upgrade")
files[binary["url"]] = b'x' * len(payload)
run("checksum", "upgrade")
assert exe.read_bytes() == original
files[binary["url"]] = payload
run("upgraded to 9.0.0", "upgrade", ok=True)
assert exe.read_bytes() == payload and Path("alias").is_symlink()
assert json.loads((root/"release.json").read_text()) == dict(channel="stable", sequence=7, version="9.0.0")
assert {agent for _, agent in requests} == {"thorn/stable/" + Path("VERSION").read_text().strip()}
print("thorn upgrade: ok")
PY
