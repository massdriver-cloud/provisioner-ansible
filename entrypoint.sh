#!/bin/bash
set -euo pipefail

# Define colors
RED='\033[0;31m'
YELLOW='\033[0;33m'
GREEN='\033[0;32m'
NC='\033[0m' # No Color (reset)

entrypoint_dir="/massdriver"

params_path="$entrypoint_dir/params.json"
connections_path="$entrypoint_dir/connections.json"
config_path="$entrypoint_dir/config.json"
inventory_path="$entrypoint_dir/inventory.json"
outputs_path="$entrypoint_dir/outputs.json"

# Utility function for extracting JSON booleans with default values (since jq "//" doesn't work for properly for booleans)
jq_bool_default() {
  local query="${1:-}"
  local default="${2:-}"
  local data="${3:-}"

  if [ -z "$query" ] || [ -z "$default" ] || [ -z "$data" ]; then
    echo -e "${RED}jq_bool_default: missing argument(s)${NC}"
    exit 1
  fi

  jq -r "if $query == null then $default else $query end" "$data"
}

# Utility function for configuring SSH for host connections
setup_ssh() {
    local private_key
    private_key=$(jq -r '.ssh.private_key // empty' "$config_path")

    if [ -z "$private_key" ]; then
        return
    fi

    echo "Configuring SSH for host connections..."
    mkdir -p ~/.ssh
    chmod 700 ~/.ssh
    echo "$private_key" > ~/.ssh/id_rsa
    chmod 600 ~/.ssh/id_rsa

    # Accept new host keys on first connect, but reject changed keys
    cat > ~/.ssh/config <<EOF
Host *
    StrictHostKeyChecking accept-new
EOF
    chmod 600 ~/.ssh/config

    echo -e "${GREEN}SSH configured successfully.${NC}"
}

# Utility function for creating an attestation. An attestation that can't be
# created never fails the deployment.
attest() {
    if ! xo attestation "$@"; then
        echo -e "${YELLOW}Warning: could not create the $1 attestation. Continuing.${NC}"
    fi
}

# Utility function for evaluating Checkov policies
evaluate_checkov() {
    if [ "$checkov_enabled" = "true" ]; then
        echo "Evaluating Checkov policies..."

        # The compliance attestation reads a full JSON report, which --quiet would
        # cut down to failed checks, so it gets a run of its own.
        if checkov -d . --framework ansible --soft-fail -o json > checkov.json; then
            attest compliance --format checkov --input checkov.json
        else
            echo -e "${YELLOW}Warning: could not run Checkov for the compliance attestation. Continuing.${NC}"
        fi

        checkov_flags=()

        if [ "$checkov_quiet" = "true" ]; then
            checkov_flags+=(--quiet)
        fi
        if [ "$checkov_halt_on_failure" = "false" ]; then
            checkov_flags+=(--soft-fail)
        fi

        checkov -d . --framework ansible "${checkov_flags[@]}"
    fi
}

# Extract Checkov configuration
checkov_enabled=$(jq_bool_default '.checkov.enable' true "$config_path")
checkov_quiet=$(jq_bool_default '.checkov.quiet' true "$config_path")
checkov_halt_on_failure=$(jq_bool_default '.checkov.halt_on_failure' false "$config_path")

# TODO: this can eventually be removed after MASSDRIVER_PACKAGE_NAME is fully deprecated
if [ -z "${MASSDRIVER_INSTANCE_ID:-}" ]; then
    export MASSDRIVER_INSTANCE_ID=$(echo "$MASSDRIVER_PACKAGE_NAME" | sed 's/-[a-z0-9]\{4\}$//')
fi

cd "bundle/$MASSDRIVER_STEP_PATH"

# Ansible ignores ansible.cfg in a world-writable working directory, so point at it explicitly
if [ -f ansible.cfg ]; then
    export ANSIBLE_CONFIG="$PWD/ansible.cfg"
fi
export ANSIBLE_FORCE_COLOR=true

case $MASSDRIVER_DEPLOYMENT_ACTION in
    plan )
        playbook=playbook.yml
        playbook_flags=(--check --diff)
        ;;
    provision )
        playbook=playbook.yml
        playbook_flags=()
        ;;
    decommission )
        playbook=decommission.yml
        playbook_flags=()
        ;;
    *)
        echo -e "${RED}Error: Unsupported deployment action '$MASSDRIVER_DEPLOYMENT_ACTION'. Expected 'plan', 'provision', or 'decommission'.${NC}"
        exit 1
        ;;
esac

if [ ! -f "$playbook" ]; then
    echo -e "${RED}Error: $playbook not found in step directory '$MASSDRIVER_STEP_PATH'.${NC}"
    exit 1
fi

# Params and connections are passed to the playbook as extra vars
ansible_flags=(-e "@$params_path" -e "@$connections_path")

# The inventory comes from config. Without one, the playbook runs against localhost.
inventory=$(jq -c '.inventory // empty' "$config_path")
if [ -n "$inventory" ]; then
    if [ "$(jq -r 'type' <<< "$inventory")" != "object" ]; then
        echo -e "${RED}Error: config.inventory must be an object in Ansible's YAML/JSON inventory format.${NC}"
        exit 1
    fi
    echo "$inventory" > "$inventory_path"
    ansible_flags+=(-i "$inventory_path")
fi

setup_ssh

if [ -f requirements.yml ]; then
    echo "Installing Ansible Galaxy requirements..."
    ansible-galaxy install -r requirements.yml
fi

if [ "$MASSDRIVER_DEPLOYMENT_ACTION" != "decommission" ]; then
    evaluate_checkov
fi

# The massdriver_outputs callback plugin writes set_stats data here
export MASSDRIVER_ANSIBLE_OUTPUTS_PATH="$outputs_path"
echo '{}' > "$outputs_path"

ansible-playbook "${ansible_flags[@]}" "${playbook_flags[@]}" "$playbook"

# Publish or delete resources based on deployment action
case "$MASSDRIVER_DEPLOYMENT_ACTION" in
    provision )
        xo resource provision -o "$outputs_path"
        ;;
    decommission )
        xo resource decommission
        ;;
esac
