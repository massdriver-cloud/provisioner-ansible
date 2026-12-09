#!/bin/bash
# Stand-in for xo during local tests: shows what would be published instead of calling the Massdriver API.
set -euo pipefail
echo "[xo-stub] xo $*"
if [ "${1:-}" = "resource" ] && [ "${2:-}" = "provision" ]; then
    outputs="${4:?}"
    echo "[xo-stub] outputs:"; cat "$outputs"
    step_dir="/massdriver/bundle/$MASSDRIVER_STEP_PATH"
    for tmpl in "$step_dir"/resource_*.jq; do
        [ -f "$tmpl" ] || continue
        field=$(basename "$tmpl" .jq); field=${field#resource_}
        echo "[xo-stub] resource \"$field\":"
        jq -n --slurpfile params /massdriver/params.json --slurpfile connections /massdriver/connections.json \
              --slurpfile envs /massdriver/envs.json --slurpfile secrets /massdriver/secrets.json --slurpfile outputs "$outputs" \
              '{params: $params[0], connections: $connections[0], envs: $envs[0], secrets: $secrets[0], outputs: $outputs[0]}' \
            | jq -f "$tmpl"
    done
fi
