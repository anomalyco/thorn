"""Verify the runtime library, not just the version of the Python executable."""
import hashlib
import json
import sqlite3
import ssl
import sys
from pathlib import Path

prefix = Path(sys.executable).resolve().parent.parent
runtime = prefix / "lib/runtime"
mapped = {Path(line.split(maxsplit=5)[5].strip()) for line in Path("/proc/self/maps").read_text().splitlines() if "/" in line}
for prefix_name in ["libsqlite3.so.", "libssl.so.", "libcrypto.so."]:
    libs = [lib for lib in mapped if lib.name.startswith(prefix_name)]
    assert libs and all(lib.parent == runtime for lib in libs), (prefix_name, libs)
print(json.dumps({
    "sqlite": sqlite3.sqlite_version,
    "sqlite_digest": hashlib.sha256((runtime / "libsqlite3.so.0").read_bytes()).hexdigest(),
    "openssl": ssl.OPENSSL_VERSION,
    "directory": str(runtime),
}))
