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
keys_dir="$HOME/.ssh/hosts"

stash_key="provisioner/ansible/hosts"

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

# Utility function for finding the hosts to run against. Sets $hosts to a JSON
# list of {hostname, user, private_key} and $hosts_source to where they came from.
#   1. The ssh_authentication connection, deep-merged with config.ssh_authentication
#   2. The instance stash entry $stash_key: {"hosts": [...]}, with
#      config.ssh_authentication applied to every host
resolve_hosts() {
    local connection
    connection=$(jq -c -s '(.[1].ssh_authentication // {}) * (.[0].ssh_authentication // {})' "$config_path" "$connections_path")
    if [ -n "$(jq -r '.hostname // empty' <<< "$connection")" ]; then
        hosts=$(jq -c '[.]' <<< "$connection")
        hosts_source="the ssh_authentication connection"
        return
    fi

    local entry status=0
    entry=$(xo stash get "$stash_key" --scope instance) || status=$?
    case $status in
        0 ) ;;
        2 )
            hosts='[]'
            return
            ;;
        * )
            echo -e "${RED}Error: could not read the instance stash entry '$stash_key'.${NC}"
            exit 1
            ;;
    esac

    if ! jq -e 'type == "object" and (.hosts | type) == "array"' <<< "$entry" > /dev/null 2>&1; then
        echo -e "${RED}Error: the instance stash entry '$stash_key' must be a JSON object with a \"hosts\" list.${NC}"
        exit 1
    fi
    hosts=$(jq -c --argjson overrides "$(jq -c '.ssh_authentication // {}' "$config_path")" \
        '[.hosts[] | if type == "object" then . * $overrides else . end]' <<< "$entry")
    hosts_source="the instance stash entry '$stash_key'"
}

# Utility function for checking that every host has the required fields and a unique hostname
validate_hosts() {
    local errors
    errors=$(jq -r '
        (to_entries[] | .key as $i | .value |
            if type != "object" then "host \($i) is not an object"
            else ["hostname", "user", "private_key"][] as $field
                | select((.[$field] | type) != "string" or .[$field] == "")
                | "host \($i) is missing \"\($field)\""
            end),
        ([.[] | objects | .hostname | strings] | group_by(.) | map(select(length > 1)[0])[]
            | "hostname \"\(.)\" appears more than once"),
        (.[] | objects | .hostname | strings
            | select(test("^(localhost(\\..*)?|127\\..*|::1|0\\.0\\.0\\.0)$"; "i"))
            | "hostname \"\(.)\" is the local machine")
    ' <<< "$hosts")

    if [ -n "$errors" ]; then
        echo -e "${RED}Error: invalid hosts from $hosts_source:${NC}"
        echo "$errors" | sed 's/^/  - /'
        exit 1
    fi
}

# Utility function for checking that every play targets hosts from the
# inventory and none targets localhost
check_targets() {
    local targets
    targets=$(ANSIBLE_FORCE_COLOR=false ansible-playbook "${ansible_flags[@]}" --list-hosts "$playbook" | awk '
        /^ +hosts \([0-9]+\):/ { in_hosts = 1; next }
        in_hosts && NF == 1 { print $1; next }
        { in_hosts = 0 }')

    if grep -qixE 'localhost|127\.[0-9.]+|::1' <<< "$targets"; then
        echo -e "${RED}Error: a play in $playbook targets localhost. Plays run against the inventory's hosts: use 'hosts: all'.${NC}"
        exit 1
    fi
}

# Utility function for writing each host's key and the inventory
write_inventory() {
    local count i
    count=$(jq 'length' <<< "$hosts")

    mkdir -p "$keys_dir"
    chmod 700 ~/.ssh "$keys_dir"
    for ((i = 0; i < count; i++)); do
        jq -r ".[$i].private_key" <<< "$hosts" > "$keys_dir/host-$i"
        chmod 600 "$keys_dir/host-$i"
    done

    # Accept new host keys on first connect, but reject changed keys
    cat > ~/.ssh/config <<EOF
Host *
    StrictHostKeyChecking accept-new
EOF
    chmod 600 ~/.ssh/config

    jq --arg keys_dir "$keys_dir" '
        reduce to_entries[] as $host ({all: {hosts: {}}};
            .all.hosts[$host.value.hostname] = {
                ansible_host: $host.value.hostname,
                ansible_user: $host.value.user,
                ansible_ssh_private_key_file: "\($keys_dir)/host-\($host.key)"
            })
    ' <<< "$hosts" > "$inventory_path"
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
        playbook_name=playbook
        playbook_flags=(--check --diff)
        ;;
    provision )
        playbook_name=playbook
        playbook_flags=()
        ;;
    decommission )
        playbook_name=decommission
        playbook_flags=()
        ;;
    *)
        echo -e "${RED}Error: Unsupported deployment action '$MASSDRIVER_DEPLOYMENT_ACTION'. Expected 'plan', 'provision', or 'decommission'.${NC}"
        exit 1
        ;;
esac

playbook=""
for candidate in "$playbook_name.yml" "$playbook_name.yaml"; do
    if [ -f "$candidate" ]; then
        playbook="$candidate"
        break
    fi
done

if [ -z "$playbook" ]; then
    if [ "$MASSDRIVER_DEPLOYMENT_ACTION" = "decommission" ]; then
        echo "No decommission.yml or decommission.yaml in step directory '$MASSDRIVER_STEP_PATH'. Skipping the playbook."
        xo resource decommission
        exit 0
    fi
    echo -e "${RED}Error: playbook.yml or playbook.yaml not found in step directory '$MASSDRIVER_STEP_PATH'.${NC}"
    exit 1
fi

resolve_hosts

if [ "$(jq 'length' <<< "$hosts")" -eq 0 ]; then
    case $MASSDRIVER_DEPLOYMENT_ACTION in
        plan )
            evaluate_checkov
            echo -e "${YELLOW}No hosts yet: they come from the ssh_authentication connection or the instance stash entry '$stash_key', which an earlier step writes on provision. Skipping the playbook.${NC}"
            exit 0
            ;;
        provision )
            echo -e "${RED}Error: no hosts found. Connect an ssh_authentication resource, or have an earlier step write the instance stash entry '$stash_key'.${NC}"
            exit 1
            ;;
        decommission )
            echo -e "${YELLOW}Warning: no hosts found. Skipping $playbook.${NC}"
            xo resource decommission
            exit 0
            ;;
    esac
fi

validate_hosts
echo "Running against $(jq 'length' <<< "$hosts") host(s) from $hosts_source."
write_inventory

# Params and connections are passed to the playbook as extra vars
ansible_flags=(-i "$inventory_path" -e "@$params_path" -e "@$connections_path")

if [ -f requirements.yml ]; then
    echo "Installing Ansible Galaxy requirements..."
    ansible-galaxy install -r requirements.yml
fi

check_targets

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
