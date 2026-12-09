#!/bin/bash
set -euo pipefail
shopt -s nullglob

# Define colors
RED='\033[0;31m'
YELLOW='\033[0;33m'
GREEN='\033[0;32m'
NC='\033[0m' # No Color (reset)

entrypoint_dir="/massdriver"

params_path="$entrypoint_dir/params.json"
connections_path="$entrypoint_dir/connections.json"
config_path="$entrypoint_dir/config.json"
envs_path="$entrypoint_dir/envs.json"
secrets_path="$entrypoint_dir/secrets.json"

# dependencies.json is the current name for connections.json; prefer it when present.
if [ -f "$entrypoint_dir/dependencies.json" ]; then
    connections_path="$entrypoint_dir/dependencies.json"
fi

# Generated files live outside the bundle so they aren't mistaken for bundle content.
work_dir="$entrypoint_dir/ansible"
mkdir -p "$work_dir"

# Missing optional inputs default to empty objects.
for f in "$config_path" "$envs_path" "$secrets_path"; do
    [ -f "$f" ] || echo '{}' > "$f"
done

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

# Utility function for configuring SSH for host connections and private git sources
setup_ssh() {
    mkdir -p ~/.ssh
    chmod 700 ~/.ssh

    # The container is ephemeral, so known_hosts always starts empty. Accept new
    # host keys on first connect, but reject changed keys within a run.
    cat > ~/.ssh/config <<EOF
Host *
    StrictHostKeyChecking accept-new
EOF
    chmod 600 ~/.ssh/config

    local private_key
    private_key=$(jq -r '.ssh.private_key // empty' "$config_path")
    if [ -n "$private_key" ]; then
        echo "Configuring SSH private key..."
        # ssh rejects keys without a trailing newline
        printf '%s\n' "$private_key" > ~/.ssh/id_massdriver
        chmod 600 ~/.ssh/id_massdriver
        export ANSIBLE_PRIVATE_KEY_FILE=~/.ssh/id_massdriver
        export GIT_SSH_COMMAND="ssh -i $HOME/.ssh/id_massdriver"
    fi

    local ssh_user
    ssh_user=$(jq -r '.ssh.user // empty' "$config_path")
    if [ -n "$ssh_user" ]; then
        export ANSIBLE_REMOTE_USER="$ssh_user"
    fi
}

# Utility function for evaluating Checkov policies
evaluate_checkov() {
    if [ "$checkov_enabled" = "true" ]; then
        echo -e "\nEvaluating Checkov policies..."
        checkov_flags=()

        if [ "$checkov_quiet" = "true" ]; then
            checkov_flags+=(--quiet)
        fi
        if [ "$checkov_halt_on_failure" = "false" ]; then
            checkov_flags+=(--soft-fail)
        fi

        checkov -d . --framework ansible "${checkov_flags[@]}"
        echo -e "${GREEN}Checkov evaluation completed.${NC}"
    fi
}

# Renders a JSON extra-vars file from an input file, using <name>.jq in the step
# directory if present, otherwise the given default jq filter.
render_vars() {
    local name="$1" input="$2" default_filter="$3" out="$work_dir/$1.json"
    if [ -f "$name.jq" ]; then
        jq -f "$name.jq" "$input" > "$out"
    else
        jq "$default_filter" "$input" > "$out"
    fi
    if [ "$(jq -r 'type' "$out")" != "object" ]; then
        echo -e "${RED}Error: $name vars must be a JSON object (check $name.jq).${NC}"
        exit 1
    fi
    extra_vars+=(-e "@$out")
}

# Extract provisioner configuration
playbook=$(jq -r '.playbook // "playbook.yml"' "$config_path")
decommission_playbook=$(jq -r '.decommission_playbook // empty' "$config_path")
inventory=$(jq -r '.inventory // empty' "$config_path")
galaxy_requirements=$(jq -r '.galaxy_requirements // "requirements.yml"' "$config_path")
limit=$(jq -r '.limit // empty' "$config_path")
tags=$(jq -r '.tags // empty' "$config_path")
skip_tags=$(jq -r '.skip_tags // empty' "$config_path")
forks=$(jq -r '.forks // empty' "$config_path")
verbosity=$(jq -r '.verbosity // 0' "$config_path")
check_on_plan=$(jq_bool_default '.check_on_plan' true "$config_path")
diff=$(jq_bool_default '.diff' true "$config_path")

# Extract Checkov configuration
checkov_enabled=$(jq_bool_default '.checkov.enable' true "$config_path")
checkov_quiet=$(jq_bool_default '.checkov.quiet' true "$config_path")
checkov_halt_on_failure=$(jq_bool_default '.checkov.halt_on_failure' false "$config_path")

# TODO: this can eventually be removed after MASSDRIVER_PACKAGE_NAME is fully deprecated
if [ -z "${MASSDRIVER_INSTANCE_ID:-}" ]; then
    export MASSDRIVER_INSTANCE_ID=$(echo "${MASSDRIVER_PACKAGE_NAME:-}" | sed 's/-[a-z0-9]\{4\}$//')
fi

case "$MASSDRIVER_DEPLOYMENT_ACTION" in
    plan | provision | decommission ) ;;
    *)
        echo -e "${RED}Error: Unsupported deployment action '$MASSDRIVER_DEPLOYMENT_ACTION'. Expected 'plan', 'provision', or 'decommission'.${NC}"
        exit 1
        ;;
esac

cd "bundle/$MASSDRIVER_STEP_PATH"

# Ansible ignores ansible.cfg in a world-writable working directory, so point at it explicitly.
if [ -f ansible.cfg ]; then
    export ANSIBLE_CONFIG="$PWD/ansible.cfg"
fi
export ANSIBLE_FORCE_COLOR=true
export ANSIBLE_RETRY_FILES_ENABLED=false

# Resolve the playbook to run
if [ "$MASSDRIVER_DEPLOYMENT_ACTION" = "decommission" ]; then
    if [ -z "$decommission_playbook" ]; then
        for candidate in decommission.yml decommission.yaml; do
            if [ -f "$candidate" ]; then
                decommission_playbook="$candidate"
                break
            fi
        done
    fi
    if [ -z "$decommission_playbook" ]; then
        echo -e "${RED}Error: No decommission playbook found. Ansible has no built-in destroy, so add a decommission.yml to the step directory that removes what $playbook created, set 'decommission_playbook' in the step config (it may be the same playbook if it branches on 'massdriver.deployment_action'), or set 'skip_on_delete: true' on the step.${NC}"
        exit 1
    fi
    playbook="$decommission_playbook"
fi

if [ ! -f "$playbook" ]; then
    echo -e "${RED}Error: Playbook '$playbook' not found in step directory '$MASSDRIVER_STEP_PATH'.${NC}"
    exit 1
fi

# Build extra vars. Later files take precedence over earlier ones.
extra_vars=()
render_vars params "$params_path" '.'
if [ -f dependencies.jq ]; then
    render_vars dependencies "$connections_path" '.'
else
    render_vars connections "$connections_path" '.'
fi
render_vars envs "$envs_path" '{envs: .}'
render_vars secrets "$secrets_path" '{secrets: .}'

jq -n \
    --arg deployment_action "$MASSDRIVER_DEPLOYMENT_ACTION" \
    --arg deployment_id "${MASSDRIVER_DEPLOYMENT_ID:-}" \
    --arg instance_id "${MASSDRIVER_INSTANCE_ID:-}" \
    --arg organization_id "${MASSDRIVER_ORGANIZATION_ID:-}" \
    --arg bundle_name "${MASSDRIVER_BUNDLE_NAME:-}" \
    --arg bundle_version "${MASSDRIVER_BUNDLE_VERSION:-}" \
    --arg step_path "$MASSDRIVER_STEP_PATH" \
    --slurpfile params "$params_path" \
    '{massdriver: {
        deployment_action: $deployment_action,
        deployment_id: $deployment_id,
        instance_id: $instance_id,
        organization_id: $organization_id,
        bundle_name: $bundle_name,
        bundle_version: $bundle_version,
        step_path: $step_path,
        name_prefix: ($params[0].md_metadata.name_prefix // null)
    }}' > "$work_dir/massdriver.json"
extra_vars+=(-e "@$work_dir/massdriver.json")

jq '.extra_vars // {}' "$config_path" > "$work_dir/config_extra_vars.json"
extra_vars+=(-e "@$work_dir/config_extra_vars.json")

# Resolve inventory, in priority order:
#   1. config.inventory (a path relative to the step directory, or a host list like "10.0.0.1,10.0.0.2,")
#   2. inventory.jq rendered against {params, connections, envs, secrets}
#   3. an inventory file or directory in the step directory
#   4. localhost, using the provisioner's Python (which has the cloud SDKs installed)
if [ -z "$inventory" ] && [ -f inventory.jq ]; then
    echo "Rendering inventory from inventory.jq..."
    jq -n \
        --slurpfile params "$params_path" \
        --slurpfile connections "$connections_path" \
        --slurpfile envs "$envs_path" \
        --slurpfile secrets "$secrets_path" \
        '{params: $params[0], connections: $connections[0], dependencies: $connections[0], envs: $envs[0], secrets: $secrets[0]}' \
        | jq -f inventory.jq > "$work_dir/inventory.json"
    inventory="$work_dir/inventory.json"
fi
if [ -z "$inventory" ]; then
    for candidate in inventory inventory.yml inventory.yaml inventory.ini inventory.json hosts hosts.yml hosts.yaml hosts.ini; do
        if [ -e "$candidate" ]; then
            inventory="$candidate"
            break
        fi
    done
fi
if [ -z "$inventory" ]; then
    cat > "$work_dir/inventory.json" <<'EOF'
{"all": {"hosts": {"localhost": {"ansible_connection": "local", "ansible_python_interpreter": "{{ ansible_playbook_python }}"}}}}
EOF
    inventory="$work_dir/inventory.json"
fi
echo "Using inventory: $inventory"

# Common ansible-playbook flags
ansible_flags=(-i "$inventory" "${extra_vars[@]}")
[ -n "$limit" ] && ansible_flags+=(--limit "$limit")
[ -n "$tags" ] && ansible_flags+=(--tags "$tags")
[ -n "$skip_tags" ] && ansible_flags+=(--skip-tags "$skip_tags")
[ -n "$forks" ] && ansible_flags+=(--forks "$forks")
if ! [[ "$verbosity" =~ ^[0-4]$ ]]; then
    echo -e "${RED}Error: verbosity must be an integer from 0 to 4, got '$verbosity'.${NC}"
    exit 1
fi
if [ "$verbosity" -gt 0 ]; then
    ansible_flags+=("-$(printf 'v%.0s' $(seq 1 "$verbosity"))")
fi

setup_ssh

# Install Python dependencies needed by the playbook's modules
if [ -f requirements.txt ]; then
    echo "Installing Python requirements from requirements.txt..."
    pip install --quiet --disable-pip-version-check -r requirements.txt
fi

# Install roles and collections
if [ -f "$galaxy_requirements" ]; then
    echo "Installing Ansible Galaxy requirements from $galaxy_requirements..."
    ansible-galaxy install -r "$galaxy_requirements"
fi

ansible-playbook "${ansible_flags[@]}" --syntax-check "$playbook"

outputs_path="$work_dir/outputs.json"
rm -f "$outputs_path"
export MASSDRIVER_ANSIBLE_OUTPUTS_PATH="$outputs_path"

case "$MASSDRIVER_DEPLOYMENT_ACTION" in
    plan )
        evaluate_checkov
        if [ "$check_on_plan" = "true" ]; then
            plan_flags=(--check)
            [ "$diff" = "true" ] && plan_flags+=(--diff)
            echo -e "\nRunning playbook $playbook in check mode..."
            ansible-playbook "${ansible_flags[@]}" "${plan_flags[@]}" "$playbook"
        else
            echo -e "${YELLOW}check_on_plan is disabled. Skipping check mode run.${NC}"
        fi
        ;;

    provision )
        evaluate_checkov
        provision_flags=()
        [ "$diff" = "true" ] && provision_flags+=(--diff)
        echo -e "\nRunning playbook $playbook..."
        ansible-playbook "${ansible_flags[@]}" "${provision_flags[@]}" "$playbook"

        if [ ! -f "$outputs_path" ]; then
            echo -e "${YELLOW}No outputs were captured from the playbook run. Defaulting to empty outputs.${NC}"
            echo '{}' > "$outputs_path"
        fi
        xo resource provision -o "$outputs_path"
        ;;

    decommission )
        echo -e "\nRunning decommission playbook $playbook..."
        ansible-playbook "${ansible_flags[@]}" "$playbook"
        xo resource decommission
        ;;
esac
