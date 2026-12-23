#!/usr/bin/env bash
set -euo pipefail
[[ ${VERSION:?} =~ ^[0-9]+\.[0-9]+\.[0-9]+(-dev-[0-9]+)?$ ]]
# Without ./, npm interprets dist/name as a GitHub owner/repo shorthand.
npm publish "./dist/anomaly-thorn-$VERSION.tgz" --tag latest --access public --ignore-scripts "$@"