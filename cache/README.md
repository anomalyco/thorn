# Global binary cache

On a local miss Thorn requests `https://anoma.ly/thorn/cache/v1/<build-key>.meta`.
Only registry builds with registry-only dependencies qualify. Local/Git sources,
delegated recipes and direct archive extraction skip lookup; selecting a private
GitHub repo disables it entirely. `THORN_CACHE=0` skips global lookup,
`THORN_OFFLINE=1` disables downloads, `THORN_VERBOSE=1` reports misses.
No client uploads. Every step's build key is input-addressed (hashing builder
policy, action, source, shell, toolchain, and its direct inputs' build IDs), so
Thorn computes every key in a plan upfront without building or downloading tools
and without any hint file. On a hit, Thorn fetches the root output and only
the runtime records referenced by its canonical output tree (store RPATHs,
wrappers and links), skipping build-only tools such as gcc, make, rust and
cmake. Fetched records stay unpublished until the whole runtime closure is
verified, so a missing runtime dependency falls back to the normal build. The
signed metadata and archive format are unchanged; references are discovered
from the portable tree on import. `thorn pack` always includes the full build
graph, but new indexes record their roots and each record's `runtime` references
so `thorn restore` materializes only that runtime closure. Cache misses use the
normal dependency-first build. Fetch steps (`network: true`) are ordinary
records with input-addressed keys: they are predicted, restored, packed and
published like any other build, and a hit skips the fetch.

The key hashes the local identity, including platform, builder policy, action,
shell, toolchain and direct input build IDs. A pinned Ed25519 key authenticates
`anomaly.thorn.cache.v1\n<build-key>\n<blob-sha256><tree-sha256>\n`.
The client checks the `.tar.zst` hash before extraction and the tree digest before
atomic installation, using portable restore's relocation path. Each key is looked
up once per run. A missing entry falls back to building silently; an entry that
fails a signature, metadata, transfer or digest check is reported and also falls
back. Local corruption still fails verification. `tests/cache-trust.sh` serves
forged entries to a client that pins a disposable key.

The client pins two keys and trusts them equally: the reviewed local publisher
and the on-demand builder below. Nothing reviews the builder's output before it
is signed, and clients can't tell the signers apart. Signed entries are
immutable and there is no revocation list. Removing a compromised key requires
a client release without its pin.

## Build on a cache miss

The public Worker returns the miss immediately and uses a service binding to
notify `thorn-cache-builder` in the background. Only `GET` misses for a
well-formed `.meta` key qualify. The internal service has no public URL. Its
allowlist maps exact build hashes to reviewed public Linux package selections
and plan hashes. A request cannot supply a URL, recipe or version. Thorn
continues locally; a later install can use the signed result.

A single Coordinator Durable Object (`Builder`, named `queue`) deduplicates
misses per build key and exposes a pull-based work queue authenticated with a
constant-time `BUILDER_TOKEN` check (`/internal/claim`, `/internal/queue-status`,
`/internal/heartbeat/<key>`, `/internal/submit/<key>`,
`/internal/submit/<key>/{init,part/<n>,complete,abort}`, `/internal/fail/<key>`).
Each `approved.json` entry may specify `platform` (target) and `runsOn` (builder
host), both defaulting to `linux-amd64` (allowing cross-compiled entries such as
`platform: "android-arm64", runsOn: "linux-amd64"`). Builders send
`{ platforms: [...] }` to `/internal/claim` and only receive jobs whose `runsOn`
matches. Outbound-polling bare-metal builders (`cache/builder/builder.mjs` on
Inferno's `builder` pool) serve `linux-amd64`, and on-demand ephemeral Blacksmith
runners (`.github/workflows/cache-builder.yml`) drain `linux-arm64` and
`windows-amd64` with `--drain --max-jobs`. Archives > 50 MiB (up to 1 GiB) are
uploaded in 32 MiB parts via staged R2 multipart upload to stay under Cloudflare
Pro's 100 MB request body limit.

The builder holds zero signing keys, zero R2 credentials, and opens zero inbound
ports. On submission, the Worker independently verifies the submitted `plan`
against `approved.json`, checks the v3 pack index, record ID and identity hash,
computes SHA-256 while streaming the archive directly to R2 (enforcing the exact
size and digest before EOF), signs `anomaly.thorn.cache.v1\n<key>\n<blob><tree>\n`
with `CACHE_BUILD_SIGNING_KEY`, and commits `v1/<key>` atomically. A crashed
builder's lease expires and is automatically re-queued up to three attempts; a
permanent build failure holds the key for a week with the build log tail. Job
status is private under `jobs/<key>` in the cache bucket: `queued`, `building`,
`published`, `exists` (another publisher won) or `failed`.

### Deploy the coordinator and bare-metal builder

Run `cache/demand/deploy` from an authorized maintainer machine with `cf`,
Wrangler, the `anomaly-secrets` AWS profile and the signing public key pin in
`src/session.blood` (`cache_keys`). The dedicated Ed25519 PKCS#8 key, base64 encoded, lives in
AWS Secrets Manager at `thorn/production/CACHE_BUILD_SIGNING_KEY`. Only the
coordinator Worker receives `CACHE_BUILD_SIGNING_KEY` and `BUILDER_TOKEN`.
The public upload key and release signing key are independent. Thorn 0.3.2+
accepts both cache signers.

The builder must run the current release with the registry clients resolve,
or its keys never match a request. After every Thorn release and every
`thorn-packages` change that should reach the builder, from `cache/demand`:

```sh
node catalog.mjs "$(cat ../../VERSION)" "$(git -C ../../../thorn-packages rev-parse origin/dev)"
# Merge additional target platforms without wiping existing entries:
# node catalog.mjs --platform android-arm64 --merge "$VERSION" "$REV" <packages...>
# node catalog.mjs --platform linux-arm64 --merge --thorn /path/to/thorn "$VERSION" "$REV" <packages...>
./deploy
```

`catalog.mjs` downloads the release, verifies its release signature, exports
the registry commit (which must be on `origin/dev`) and recomputes every
approved key and plan. Pass package selections to change the allowlist.
`image/release.json` records the exact CLI and registry pins to install on
the bare-metal builder host (see `cache/builder/README.md`). Deploy the
coordinator before binding the public Worker.
Run `node --test tests/{global-cache,demand,builder-e2e}.mjs` from the root.

The catalog derives each key the way `src/execute.blood` does, purely from
`thorn plan --json`. A key that drifts from Thorn's yields a `wrong build`
failure on the first miss.

## Publish one reviewed public build

Use a clean trusted builder with the official registry and no overrides. Keep the
signing key on a separate trusted signer, outside the builder and repository.
Never sign private packages, untrusted packs, or outputs containing private inputs.
Inspect the entire index and unpacked output before approving its exact index hash.
The publisher's checks only catch some unsafe inputs; review is the trust boundary.

```sh
THORN_CACHE=0 THORN_HOME="$(mktemp -d)" thorn pack ./pack hello
# On signer, using the reviewed digest and full record ID from that index:
node cache/publish.mjs ./pack "$index_sha256" "$record_id" "$key_file"
```

Only the selected compressed output and signed hashes leave the signer. The
Worker verifies signatures and streams to private R2 with a SHA-256 constraint
and create-only precondition. A repeat must match existing metadata. The 100 MB
compressed cap keeps uploads within a single Worker request. Publish every
record listed in the root's `runtime` array too, or its global hit will fall
back to building those packages; the pack index records those IDs so a reviewer
can select them. Bump the namespace and client pin for key rotation.
Run `node --test tests/global-cache.mjs`; the live smoke test uses
`bash tests/global-cache.sh` on Linux with the published hello recipe.

## Deploy

Run from `cache/` with Thermite
[0.0.2](https://github.com/anomalyco/thermite/releases/tag/v0.0.2) or later and a
Cloudflare identity for the Anomaly account (`CLOUDFLARE_API_TOKEN`).
The production stack protects the Worker, the route and the private R2 bucket,
and fails to plan without the internal builder.
The production stage stores encrypted state
directly through Cloudflare's R2 REST API in the private `thermite-state`
bucket. That bucket and its `thermite-state-revisions` indefinite lock rule on
`thermite-v1/` are bootstrap resources managed out of band (see Thermite's
`docs/backends.md`); the rule prevents concurrent writers from overwriting a
revision, so keep it enabled. The artifact
bucket is `thorn-global-cache-v1`. Use the existing state key (mode 0600),
separate from the cache signing key. Do not initialize another production stage.
The Worker rate-limits uncached requests to 600 a minute per client IP and
serves hits from the edge cache.

The `/thorn/cache/v1/` path and its signers are a public interface. Thorn
0.3.1+ uses it; 0.3.0 queried a pre-release path and never uses the global
cache. Change the path or format only under a new namespace while `v1` stays served.

```sh
export THERMITE_R2_KEY_FILE="$HOME/.config/thermite/r2.key"
thermite plan --stage production
thermite apply --stage production
thermite refresh --stage production --check
```

## Build ahead on a trusted Linux machine

`thorn-builder.path` runs `thorn-builder.service` when you replace the local
`~/.config/thorn/approved.json`. A request names a reviewed public registry
commit and the exact packages approved for publication. The builder exports
that commit, builds with remote cache reads disabled, and signs and publishes
only the selected records. Existing local builds are reused. Missing requests
from public clients cannot trigger this local publisher or choose its inputs.

Install trusted copies side by side in `~/.local/opt/thorn-builder/`: `thorn`
(a verified release), `build`, `publish.mjs` and `worker.mjs` from `cache/`,
and a `registry` clone of `thorn-packages`. The builder fetches `origin/dev`
and refuses revisions outside it. To use another clone, set `REGISTRY` with
`systemctl --user edit thorn-builder.service`. Put the two units in
`~/.config/systemd/user/`. Install the cache signing key at
`~/.config/thorn/cache-v1.pem` (0600). The builder needs Node, jq, git, tar
and flock. Use a dedicated trusted account. An approval replaced during a run
starts another run when it finishes.

```sh
opt=~/.local/opt/thorn-builder
mkdir -p "$opt"
install -m755 cache/build "$opt/build"
install -m644 cache/publish.mjs cache/worker.mjs "$opt/"
install -m755 "$(command -v thorn)" "$opt/thorn"
git clone https://github.com/anomalyco/thorn-packages "$opt/registry"
install -m644 cache/thorn-builder.{path,service} ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now thorn-builder.path
# After reviewing the public recipes, their source pins and their dependencies:
rev=$(git -C ../thorn-packages rev-parse origin/dev)
jq -n --arg rev "$rev" '{revision:$rev,packages:["lua","luajit","redis","vim"]}' \
  > ~/.config/thorn/approved.new
mv ~/.config/thorn/approved.{new,json}
journalctl --user -u thorn-builder.service
```

A cache entry is immutable. A changed
recipe or build input creates a new key. For a separate signer or one-off
publication use the reviewed-pack procedure above.
