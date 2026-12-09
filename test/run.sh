#!/bin/bash
# Runs the provisioner image against the example bundle for each deployment action.
# xo is replaced with a stub, so no Massdriver API access is needed.
#
# Usage: test/run.sh [image] [action...]
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
image="${1:-massdrivercloud/provisioner-ansible:test}"
shift || true
actions=("$@")
[ ${#actions[@]} -gt 0 ] || actions=(plan provision decommission)

for action in "${actions[@]}"; do
    echo "==================== $action"
    docker run --rm \
        -e MASSDRIVER_DEPLOYMENT_ACTION="$action" \
        -e MASSDRIVER_STEP_PATH=src \
        -e MASSDRIVER_INSTANCE_ID=proj-env-example \
        -e MASSDRIVER_DEPLOYMENT_ID=test-deployment \
        -e MASSDRIVER_BUNDLE_NAME=ansible-example \
        -v "$here/bundle:/massdriver/bundle:ro" \
        -v "$here/inputs/params.json:/massdriver/params.json:ro" \
        -v "$here/inputs/connections.json:/massdriver/connections.json:ro" \
        -v "$here/inputs/envs.json:/massdriver/envs.json:ro" \
        -v "$here/inputs/secrets.json:/massdriver/secrets.json:ro" \
        -v "$here/inputs/config.json:/massdriver/config.json:ro" \
        -v "$here/xo-stub.sh:/usr/local/bin/xo:ro" \
        "$image"
done
