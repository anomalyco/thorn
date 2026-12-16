# Global binary cache

On a local miss Thorn requests `https://anoma.ly/thorn/cache/v1/<build-key>.meta`.
Only registry builds with registry-only dependencies qualify. Local/Git sources,
delegated recipes and direct archive extraction skip lookup; selecting a private
GitHub repo disables it entirely. `THORN_CACHE=0` skips global lookup,
`THORN_OFFLINE=1` disables downloads, `THORN_VERBOSE=1` reports misses.
No client uploads. On Linux, the registry's optional `cache.json` lists output
digests by build ID. Thorn uses these hints to compute a requested package's
build key without downloading its tools. It still verifies the signed root and
rejects the shortcut if the output refers to another package in the store.
Missing hints and cache misses use the normal dependency-first build. `thorn pack`
always includes the full build graph.

The key hashes the local v3 identity, including platform, builder policy, action,
shell, inputs and their canonical digests. Each pinned Ed25519 key authenticates
`anomaly.thorn.cache.v1\n<build-key>\n<blob-sha256><tree-sha256>\n`.
The client checks the `.tar.zst` hash before extraction and the tree digest before
atomic installation, using portable restore's relocation path. Any remote failure
falls back to building. Local corruption still fails verification.

## Build on a cache miss

The public Worker returns the miss immediately and uses a service binding to
notify `thorn-cache-builder` in the background. Only `GET` misses for a
well-formed `.meta` key qualify. The internal service has no public URL. Its
allowlist maps exact build hashes to reviewed public Linux package selections
and plan hashes. A request cannot supply a URL, recipe or version. Thorn
continues locally; a later install can use the signed result.

One SQLite-backed Durable Object holds the queue. Inserting a key and arming
the alarm is a transaction. The entry stays in the queue while building and
between retries. A single alarm processes one job at a time, checking R2 again
before starting a VM. A failed job backs off, then cools down for an hour after
three failures. Different builds currently share one container slot too.
The VM also refuses simultaneous builds. Failures can be retried; R2's
create-only write makes duplicate publication harmless.

The container has the pinned public CLI, its embedded registry, a small Go
HTTP server and the approved plans. It recomputes the plan hash before
running `thorn pack` under Thorn's normal sandbox and only returns a record
matching the requested key and package. The Durable Object signs the result
and streams it to R2 with an enforced SHA-256. It never passes the signing
key or Cloudflare credentials into the VM. Job status is private under
`jobs/<key>` in the cache bucket. The cache accepts records up to 100 MB.

### Deploy the internal builder

Run `cache/demand/deploy` from an authorized maintainer machine with `cf`,
Wrangler, the `anomaly-secrets` AWS profile and the release public key pin in
`src/cache.blood`. The dedicated Ed25519 PKCS#8 key, base64 encoded, lives in
AWS Secrets Manager at `thorn/production/CACHE_BUILD_SIGNING_KEY`. Only the
internal builder Worker receives it as a secret. The public upload key and
release signing key are independent. Thorn 0.3.2+ accepts both cache signers.

The deployment uses Wrangler for the Container class and Durable Object
migration, and `cf containers push` for images. The default command reuses
the pinned image. To change the allowlist, from `cache/demand` run
`node catalog.mjs <reviewed package selections...>` with the pinned binary
at `image/thorn` and the official registry next to the Thorn checkout. Review
the exact selection and plan changes, run `./deploy --image`, and commit the
catalog and new image tag. Deploy the internal service before binding the
public Worker. Run `node --test tests/{global-cache,demand}.mjs` from the root.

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
compressed cap keeps uploads within a single Worker request. Bump the namespace
and client pin for key rotation.
Run `node --test tests/global-cache.mjs`; the live smoke test uses
`bash tests/global-cache.sh` on Linux with the published hello recipe.

## Deploy

Run from `cache/` with the [native R2 Thermite CLI](https://github.com/anomalyco/thermite/pull/1)
and a Cloudflare identity for the Anomaly account (`CLOUDFLARE_API_TOKEN`).
The production stack protects the Worker, the route and the private R2 bucket.
The production stage stores encrypted state
directly through Cloudflare's R2 REST API in the private `thermite-state`
bucket. The indefinite lock rule on `thermite-v1/` prevents concurrent
writers from overwriting a revision. Keep this rule enabled. The artifact
bucket is `thorn-global-cache-v1`. Use the existing state key (mode 0600),
separate from the cache signing key. Do not initialize another production stage.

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

Install the trusted copies under `~/.local/opt/thorn-builder/` (`bin/thorn`,
`cache/build`, `cache/publish.mjs`, `cache/worker.mjs`). Put the two units in
`~/.config/systemd/user/`, adjusting the checkout path if needed. Install the
cache signing key at `~/.config/thorn/cache-v1.pem` (0600). The builder needs
Node, jq, git, tar and flock. Use a dedicated trusted account.

```sh
systemctl --user daemon-reload
systemctl --user enable --now thorn-builder.path
# After reviewing the public recipes, their source pins and their dependencies:
rev=$(git -C ../thorn-packages rev-parse HEAD)
jq -n --arg rev "$rev" '{revision:$rev,packages:["lua","luajit","redis","vim"]}' \
  > ~/.config/thorn/approved.new
mv ~/.config/thorn/approved.{new,json}
journalctl --user -u thorn-builder.service
```

After success, review `~/.cache/thorn-builder/cache.json` and commit the
updated hints in `thorn-packages`. A cache entry is immutable. A changed
recipe or build input creates a new key. For a separate signer or one-off
publication use the reviewed-pack procedure above.
