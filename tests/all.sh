#!/usr/bin/env bash
# Run after ./build.sh. --network adds tests that download packages or use
# the production global cache. A test that exits 77 was skipped.
set -uo pipefail
cd "$(dirname "$0")/.."
if [[ $(uname -s) == Darwin ]]; then
  offline=(tests/macos.sh tests/profile.sh tests/deps.sh tests/stage-install.sh tests/audit-libs.sh)
  network=(tests/macos-tools.sh)
else
  offline=(tests/cli.sh tests/catalog.sh tests/discover.sh tests/registry.sh tests/releases.sh
    tests/private.sh tests/profile.sh tests/sysroot.sh tests/deps.sh tests/stage-install.sh tests/relocation.sh tests/scheduler.sh
    tests/cores.sh tests/gc.sh tests/rpath.sh tests/audit-libs.sh tests/launch.sh tests/lock.sh tests/fetch.sh tests/import-version.sh tests/imports.sh tests/archive.sh tests/library.sh tests/upgrade.sh tests/cache-trust.sh
    "node --test tests/global-cache.mjs tests/demand.mjs tests/builder-e2e.mjs tests/builder-vm.mjs")
  network=(./smoke.sh tests/portable.sh tests/embed-example.sh tests/bun.sh tests/go.sh tests/acceptance.sh tests/global-cache.sh)
fi
tests=("${offline[@]}")
[[ ${1:-} == --network ]] && tests+=("${network[@]}")
failed=0
for test in "${tests[@]}"; do
  bash -c "$test" >".cache/all.log" 2>&1
  case $? in
    0) echo "pass $test" ;;
    77) echo "skip $test: $(tail -1 .cache/all.log)" ;;
    *) echo "FAIL $test"; grep -n -A 12 '^not ok ' .cache/all.log | head -40 || true; tail -30 .cache/all.log; failed=1 ;;
  esac
done
rm -f .cache/all.log
exit $failed
