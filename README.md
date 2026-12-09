# Ansible Provisioner

> **Beta:** this provisioner is in beta.

Runs a step with [Ansible](https://www.ansible.com/). Source: [provisioner-ansible](https://github.com/massdriver-cloud/provisioner-ansible).

## Usage

Each step runs one Ansible playbook. On every deployment action, the provisioner runs `ansible-playbook` once against the step's playbook, inventory and variables (see [Actions](#actions)).

A playbook can target two kinds of hosts:

- **Cloud APIs and services, from the provisioner container.** With no inventory, the playbook runs against `localhost`, and modules such as `amazon.aws`, `google.cloud` or `kubernetes.core` call APIs directly. This is the default.
- **Remote hosts, over SSH.** Point the inventory at hosts, usually from a dependency (for example, a VM's address and SSH key), to configure them.

Ansible keeps no state between runs, and it has no built-in destroy. So:

- the playbook should be idempotent, because it runs in full on every `provision`;
- the step needs a separate `decommission.yml` that removes what `playbook.yml` created;
- values that other bundles need must be published explicitly as outputs (see [Resources](#resources)).

## Structure

This provisioner expects the `path` to contain a playbook and a decommission playbook:

```
src/
├── playbook.yml          # run on plan (check mode) and provision
├── decommission.yml      # run on decommission
├── resource_<field>.jq   # optional: resource templates
├── params.jq             # optional: reshape params (see Inputs)
├── dependencies.jq       # optional: reshape dependencies
├── envs.jq               # optional: reshape envs
├── secrets.jq            # optional: reshape secrets
├── inventory.jq          # optional: inventory rendered from inputs
├── requirements.yml      # optional: Galaxy roles and collections
├── requirements.txt      # optional: Python packages for modules
└── ansible.cfg           # optional
```

The decommission playbook is required. If it's missing, the step fails instead of re-running the provision playbook. To use one playbook for both actions, set `decommission_playbook: '@text "playbook.yml"'` and branch on `massdriver.deployment_action`. To skip teardown, set `skip_on_delete: true` on the step.

When `requirements.yml` is present, it's installed with `ansible-galaxy install` before the playbook runs. When `requirements.txt` is present, it's installed with `pip`.

## Actions

| Action         | Runs |
|----------------|------|
| `plan`         | Checkov, then `ansible-playbook --check --diff` on `playbook.yml` |
| `provision`    | Checkov, `ansible-playbook --diff` on `playbook.yml`, then publishes [resources](#resources) |
| `decommission` | `ansible-playbook` on `decommission.yml`, then deletes the step's resources |

Before any action, the provisioner installs `requirements.txt` and `requirements.yml` if present, and runs `ansible-playbook --syntax-check`.

`plan` runs the playbook in Ansible's check mode, which predicts changes without making them. Not every module supports check mode: `command` and `shell` are skipped, for example. Playbooks whose tasks depend on results from earlier tasks can fail in check mode. In those cases, mark the task `check_mode: false`, or set `check_on_plan: false` so `plan` only does a syntax check.

## Tooling

The following tools are included in this provisioner:

* [Ansible](https://docs.ansible.com/): the `ansible` community package, which includes `ansible-core` and the common collections.
* Python SDKs for AWS (`boto3`), GCP (`google-auth`) and Kubernetes (`kubernetes`), used by the cloud collections. Azure modules need extra Python packages, which you can install with a `requirements.txt` in the step directory.
* [Checkov](https://www.checkov.io/): Included to scan playbooks for common policy and compliance violations.

Images are tagged by the `ansible` package's major version (`massdrivercloud/provisioner-ansible:14`), plus `latest`.

## Configuration

The following configuration options are available:

| Configuration Option      | Type    | Default            | Description |
|---------------------------|---------|--------------------|-------------|
| `playbook`                | string  | `playbook.yml`     | Playbook for `plan` and `provision`. |
| `decommission_playbook`   | string  | `decommission.yml` | Playbook for `decommission`. |
| `inventory`               | string  |                    | Inventory path or host list (see [Inventory](#inventory)). |
| `extra_vars`              | object  | `{}`               | Additional extra vars, with the highest precedence. |
| `galaxy_requirements`     | string  | `requirements.yml` | Galaxy requirements file, installed when present. |
| `limit`                   | string  |                    | Passed as `--limit`. |
| `tags`                    | string  |                    | Passed as `--tags`. |
| `skip_tags`               | string  |                    | Passed as `--skip-tags`. |
| `forks`                   | integer |                    | Passed as `--forks`. |
| `verbosity`               | integer | `0`                | `0`–`4`, the number of `-v` flags. |
| `check_on_plan`           | boolean | `true`             | Run the playbook in check mode on `plan`. If `false`, `plan` only does a syntax check. |
| `diff`                    | boolean | `true`             | Pass `--diff` on `plan` and `provision`. |
| `ssh.private_key`         | string  |                    | Private key for host connections and git-sourced roles. |
| `ssh.user`                | string  |                    | Remote user (`ANSIBLE_REMOTE_USER`). |
| `checkov.enable`          | boolean | `true`             | Enables Checkov policy evaluation. If `false`, Checkov will not be run. |
| `checkov.quiet`           | boolean | `true`             | Only display failed checks if `true` (adds the `--quiet` flag). |
| `checkov.halt_on_failure` | boolean | `false`            | Halt provisioning run and mark deployment as failed on a policy failure (removes the `--soft-fail` flag). |

For example:

```yaml massdriver.yaml
steps:
  - path: src
    provisioner: ansible
    config:
      inventory: '@text "inventory.yml"'
      ssh:
        user: '@text "ubuntu"'
        private_key: .dependencies.vm.ssh.private_key
```

### Inventory

The inventory is chosen from the first match below:

1. `config.inventory`: a path relative to the step directory, or a host list such as `10.0.0.1,10.0.0.2,`
2. `inventory.jq`: rendered against `{params, dependencies, connections, envs, secrets}` to produce a JSON inventory
3. A file or directory in the step directory named `inventory`, `inventory.{yml,yaml,ini,json}`, or `hosts`, `hosts.{yml,yaml,ini}`
4. `localhost` with a local connection

The localhost default runs modules with the provisioner's Python, which has the cloud SDKs installed. If you define `localhost` in your own inventory, set `ansible_python_interpreter: "{{ ansible_playbook_python }}"` so modules keep using that Python.

Example `inventory.jq` targeting a VM from a dependency:

```jq inventory.jq
{all: {hosts: {(.params.md_metadata.name_prefix): {ansible_host: .dependencies.vm.public_ip}}}}
```

SSH host keys are accepted on first connect (`StrictHostKeyChecking accept-new`), since the container starts with an empty `known_hosts`.

## Inputs

Ansible accepts inputs as variables, so this provisioner passes `params.json`, `dependencies.json`, `envs.json` and `secrets.json` to `ansible-playbook` as extra vars. Later rows take precedence over earlier ones:

| Source              | Default shape                         | Reshape with |
|---------------------|---------------------------------------|--------------|
| params              | top level (`{{ my_param }}`)          | `params.jq` |
| dependencies        | top level (`{{ my_dependency.foo }}`) | `dependencies.jq` (or `connections.jq`) |
| envs                | `{{ envs.MY_VAR }}`                   | `envs.jq` |
| secrets             | `{{ secrets.MY_SECRET }}`             | `secrets.jq` |
| deployment metadata | `{{ massdriver.deployment_action }}`, `.instance_id`, `.deployment_id`, `.organization_id`, `.bundle_name`, `.bundle_version`, `.step_path`, `.name_prefix` | — |
| `config.extra_vars` | top level                             | — |

If the variables a playbook or role expects don't match the shape of the inputs, add a JQ template to the step directory. Each template receives the corresponding JSON file as its input and must produce a JSON object, which replaces the default shape. Templates are optional: any input without one keeps its default shape.

For example, a role that expects `db_host` and `db_password` variables, in a bundle with a `postgresql-authentication` dependency named `database`:

```jq dependencies.jq
{
  db_host: .database.authentication.hostname,
  db_password: .database.authentication.password
}
```

To pass envs to modules as process environment variables (for example, cloud credentials read by `amazon.aws`), use the play-level `environment` keyword:

```yaml playbook.yml
- hosts: localhost
  environment: "{{ envs }}"
```

Use `no_log: true` on any task that handles `secrets`.

## Resources

After a `provision`, the provisioner publishes the step's resources with jq templates. Each template renders one resource named in the bundle's `resources` block. Templates come from, in priority order:

1. `steps[].resources.<name>.template` in `massdriver.yaml`
2. `resource_<name>.jq` in the step directory
3. `artifact_<name>.jq` in the step directory (legacy)

A template for a name that is not declared in `resources` fails the deployment. On `decommission`, the provisioner deletes the resources that the step has templates for.

Ansible has no outputs, so record them with [`set_stats`](https://docs.ansible.com/ansible/latest/collections/ansible/builtin/set_stats_module.html). A callback plugin built into the image collects the stats and passes them to the templates as `.outputs`. Each template receives this object and must return exactly one JSON object:

```json
{
    "params": {
        ...
    },
    "connections": {
        ...
    },
    "envs": {
        ...
    },
    "secrets": {
        ...
    },
    "outputs": {
        ...
    }
}
```

To demonstrate, let's say a bundle configures a database server and produces a `database` resource:

```yaml massdriver.yaml
resources:
  database:
    resource_type: postgresql-authentication
    required: true
```

The playbook records the values the resource needs:

```yaml playbook.yml
- name: Publish outputs
  ansible.builtin.set_stats:
    aggregate: false
    data:
      hostname: "{{ ansible_host }}"
      port: 5432
      version: "{{ postgres_version }}"
```

And `resource_database.jq` builds the resource from the outputs, params and secrets:

```jq resource_database.jq
{
  authentication: {
    hostname: .outputs.hostname,
    port: .outputs.port,
    username: .params.username,
    password: .secrets.DB_PASSWORD
  },
  infrastructure: {},
  security: {},
  specs: {
    rdbms: {
      engine: "postgresql",
      version: .outputs.version
    }
  }
}
```

Stats set with `per_host: true` appear under `.outputs.hosts.<inventory_hostname>`. Use `aggregate: false` to overwrite values: by default, `set_stats` merges dicts and adds or concatenates other values when the same key is set more than once.

## Development

```sh
make build   # build massdrivercloud/provisioner-ansible:test
make test    # build, then run plan/provision/decommission against test/bundle with xo stubbed
```
