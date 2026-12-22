#!/usr/bin/env bash
# Run after ./build.sh. Serve forged global cache entries from a loopback origin
# to an isolated build that pins disposable keys. Each must fall back to a local build.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -sm) == "Linux x86_64" ]] || { echo 'skip: cache trust fixture requires Linux x64'; exit 77; }
mkdir -p .cache/cache-trust
work=$(mktemp -d "$PWD/.cache/cache-trust/test.XXXXXXXX")
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
cp -a src cli native workspace.blood VERSION scripts pkg psychoscript "$work/"
mkdir -p "$work"/{.cache/link,bin}
for path in .cache/{native,libarchive-*,curl-*,libgit2-*,runtime.tgz}; do
  ln -s "$PWD/$path" "$work/$path"
done
cat > "$work/link.sh" <<'SH'
host=$(uname -sm)
sha=(sha256sum)
commit=test registry_revision=test blood_version=test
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
openssl genpkey -algorithm ed25519 -out other.key
python3 - <<'PY'
import hashlib, http.server, json, os, re, shutil, ssl, subprocess, threading
from pathlib import Path

requests = []
files = {}
class Server(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        requests.append(self.path)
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
    assert text.count(old) == 1, (file, old)
    path.write_text(text.replace(old, new))

def public(key):
    return subprocess.check_output(["openssl","pkey","-in",key,"-pubout","-outform","DER"])[-32:].hex()

session = Path("src/session.blood").read_text()
keys = re.search(r"cache_keys: Vec<str> = \[[^\]]*\]", session).group()
replace("src/session.blood", keys, f'cache_keys: Vec<str> = ["{public("signer.key")}"]')
replace("src/session.blood", '"https://anoma.ly/thorn/cache/v1"', f'"https://127.0.0.1:{server.server_port}/v1"')
replace("native/host.c", "CURLOPT_CAINFO, ca)", f'CURLOPT_CAINFO, "{Path("server.crt").resolve()}")')
subprocess.run(["bash","-eu","link.sh"], check=True)

reg = Path("registry")
def recipe(name, body):
    (reg/name).mkdir(parents=True)
    (reg/name/"package.json").write_text('{"description":"cache fixture","build":"source"}')
    (reg/name/"default.js").write_text(body)
    (reg/".index").mkdir(exist_ok=True)
    (reg/".index"/f"{name}.json").write_text('{"versions":["1.0.0"]}')
recipe("solo", 'export default thorn.build({name:"solo",version:thorn.version,script:"echo solo > $out/value"})')
recipe("base", 'export default thorn.build({name:"base",version:thorn.version,script:"echo base > $out/value"})')
# The link makes the output depend on another store package at runtime.
recipe("probe", '''const base = thorn.import("base")
export default thorn.build({name:"probe",version:thorn.version,env:{BASE:base.path("value")},script:'ln -s "$BASE" "$out/link"'})''')
recipe("relative", '''const base = thorn.import("base")
export default thorn.build({name:"relative",version:thorn.version,env:{BASE:base.path("value")},
  script:'ln -s "../../../$(basename "${BASE%/files/out/value}")/files/out/value" "$out/link"'})''')
recipe("compiler", 'export default thorn.build({name:"compiler",version:thorn.version,script:"echo build-only > $out/compiler"})')
recipe("libfoo", 'export default thorn.build({name:"libfoo",version:thorn.version,script:"echo foo > $out/message"})')
recipe("app", r'''const libfoo = thorn.import("libfoo")
const compiler = thorn.import("compiler")
export default thorn.build({
  name: "app", version: thorn.version, tools: [compiler], requires: [libfoo],
  env: { MESSAGE: libfoo.path("message") },
  script: `
    mkdir -p "$out/bin"
    printf '#!/bin/sh\\ncat %s\\n' "$MESSAGE" > "$out/bin/app"
    chmod +x "$out/bin/app"
  `,
})''')

thorn = str(Path("bin/thorn").resolve())
count = 0
def run(*args, cache=True):
    global count
    count += 1
    home = Path(f"home-{count}").resolve()
    env = {"HOME": str(home), "THORN_HOME": str(home/"thorn"), "THORN_REGISTRY": str(reg.resolve()),
           "THORN_VERBOSE": "1", "THORN_CACHE": str(int(cache)), "PATH": "/empty", "NO_PROXY": "*"}
    out = subprocess.run([thorn, *args], env=env, text=True, capture_output=True)
    assert out.returncode == 0, out
    assert not list((home/"thorn"/"tmp").iterdir())
    return home/"thorn", out.stderr

def records(store, name):
    return [p for p in (store/"store").iterdir() if p.name.endswith("-" + name)]

# Produce genuine records, then derive every remote entry from them.
seed, _ = run("pack", str(Path("pack").resolve()), "solo", "probe", "relative", "app", cache=False)
index = {}
for f in Path("pack").glob("*.json"):
    for r in json.loads(f.read_text())["records"]:
        index[r["identity"]["action"]["name"]] = r
assert set(index) == {"solo", "base", "probe", "relative", "compiler", "libfoo", "app"}
pack_index = next(Path("pack").glob("*.json")).stem
(reg/"cache.json").write_text(json.dumps({r["id"]: r["digest"] for r in index.values()}))

def sign(key, record_key, hashes):
    Path("message").write_text(f"anomaly.thorn.cache.v1\n{record_key}\n{hashes}\n")
    return subprocess.check_output(["openssl","pkeyutl","-sign","-rawin","-inkey",key,"-in","message"]).hex()

def serve(name, blob=None, tree=None, key="signer.key", meta=None):
    r = index[name]
    k = r["id"][:64]
    data = Path("pack", r["blob"] + ".tar.zst").read_bytes()
    hashes = r["blob"] + (tree or r["digest"])
    files.clear()
    requests.clear()
    files[f"/v1/{k}.meta"] = meta if meta is not None else (hashes + sign(key, k, hashes)).encode()
    files[f"/v1/{k}.tar.zst"] = blob if blob is not None else data
    return k

def expect(name, served, result, message=None):
    k = served
    store, log = run("build", name)
    assert requests.count(f"/v1/{k}.meta") == 1, (requests, log)
    (record,) = records(store, name)
    assert (record/"digest").read_text().strip() == index[name]["digest"], log
    if result == "restored":
        assert f"restored {name}" in log and f"build {name}" not in log, log
    else:
        assert f"build {name}" in log and f"restored {name}" not in log, log
        assert message in log, log
    return store, log

expect("solo", serve("solo"), "restored")
forged = index["solo"]["blob"] + index["solo"]["digest"] + "00" * 64
expect("solo", serve("solo", meta=forged.encode()), "build", "rejected cached solo: invalid cache signature")
expect("solo", serve("solo", key="other.key"), "build", "rejected cached solo: invalid cache signature")
expect("solo", serve("solo", blob=b"not the signed blob"), "build", "rejected cached solo: invalid cache blob")
expect("solo", serve("solo", tree="0" * 64), "build", "rejected cached solo: cache verification failed")
short = serve("solo")
files[f"/v1/{short}.meta"] = files[f"/v1/{short}.meta"][:-1]
expect("solo", short, "build", "rejected cached solo: invalid cache metadata")
large = serve("solo")
files[f"/v1/{large}.meta"] += b"0"
expect("solo", large, "build", "cache miss:")

# A direct restore that needs its input keeps the verified download for the build step.
k = serve("probe")
store, log = expect("probe", k, "restored")
assert requests.count(f"/v1/{k}.tar.zst") == 1, requests
assert "build base" in log, log
assert not (records(store, "probe")[0]/"standalone").exists()
# So does a relative link into a sibling store package.
store, log = expect("relative", serve("relative"), "restored")
(record,) = records(store, "relative")
assert "build base" in log and not (record/"standalone").exists(), log
assert (record/"files"/"out"/"link").read_text() == "base\n"
# A global cache hit restores the cached output and its runtime reference,
# never the build-only compiler even though cache.json knows its digest.
compiler_key = index["compiler"]["id"][:64]
files.clear()
requests.clear()
for name in ["app", "libfoo"]:
    r = index[name]
    record_key = r["id"][:64]
    hashes = r["blob"] + r["digest"]
    files[f"/v1/{record_key}.meta"] = (hashes + sign("signer.key", record_key, hashes)).encode()
    files[f"/v1/{record_key}.tar.zst"] = Path("pack", r["blob"] + ".tar.zst").read_bytes()
store, log = run("run", "app", "--", "app")
assert f"/v1/{compiler_key}.meta" not in requests and f"/v1/{compiler_key}.tar.zst" not in requests, requests
assert "build compiler" not in log and "restored compiler" not in log, log
assert "restored app" in log and "restored libfoo" in log, log
assert not any(p.name.endswith("-compiler") for p in (store/"store").iterdir()), log
assert any(p.name.endswith("-app") for p in (store/"store").iterdir()), log

# Restoring a full pack locally also skips the build-only compiler.
restore_home = Path("restore-home").resolve()
env = {"HOME": str(restore_home), "THORN_HOME": str(restore_home/"thorn"), "THORN_REGISTRY": str(reg.resolve()),
       "THORN_VERBOSE": "1", "THORN_CACHE": "0", "THORN_OFFLINE": "1", "PATH": "/empty", "NO_PROXY": "*"}
out = subprocess.run([thorn, "restore", str(Path("pack").resolve()), pack_index], env=env, text=True, capture_output=True)
assert out.returncode == 0, out
restored = restore_home/"thorn"/"store"
assert any(p.name.endswith("-app") for p in restored.iterdir()), out
assert any(p.name.endswith("-libfoo") for p in restored.iterdir()), out
assert not any(p.name.endswith("-compiler") for p in restored.iterdir()), out
out = subprocess.run([thorn, "run", "app", "--", "app"], env=env, text=True, capture_output=True)
assert out.returncode == 0 and out.stdout == "foo\n", out

# A miss is requested once, even though both lookups compute the same key.
files.clear()
requests.clear()
store, log = expect("probe", k, "build", "HTTP 404")
assert len(requests) == len(set(requests)), requests
print("cache trust: ok")
PY
