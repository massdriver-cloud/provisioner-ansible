# Ansible Provisioner

> **Beta:** this provisioner is in beta.

Runs a step with [Ansible](https://www.ansible.com/). Source: [provisioner-ansible](https://github.com/massdriver-cloud/provisioner-ansible).

## Usage

Each step runs one Ansible playbook against the hosts in its inventory, usually to configure servers that another bundle created. The inventory and the SSH key come from the step's config, typically from a dependency (see [Configuration](#configuration)). Params and dependencies arrive as variables, and data the playbook records with `set_stats` becomes the step's resources.

Ansible keeps no state between runs and has no built-in destroy. The playbook runs in full on every `provision`, so it should be idempotent, and the step needs a `decommission.yml` that undoes it.

## Structure

The step's `path` holds:

- `playbook.yml`, run on `plan` and `provision`.
- `decommission.yml`, run on `decommission`. It's required unless the step sets `skip_on_delete: true`.
- Optionally, `requirements.yml`, for roles and collections from Ansible Galaxy, and `ansible.cfg`.

## Actions

| Action | Runs |
|--------|------|
| `plan` | Checkov, then `ansible-playbook --check --diff playbook.yml` |
| `provision` | Checkov, `ansible-playbook playbook.yml`, then publishes [resources](#resources) |
| `decommission` | `ansible-playbook decommission.yml`, then deletes the step's resources |

When `requirements.yml` is present, `ansible-galaxy install -r requirements.yml` runs first.

`plan` runs in Ansible's [check mode](https://docs.ansible.com/ansible/latest/playbook_guide/playbooks_checkmode.html), which reports changes without making them. Modules that don't support check mode, such as `command` and `shell`, are skipped.

## Tooling

* [Ansible](https://docs.ansible.com/): the `ansible` community package, which includes `ansible-core` and the common collections.
* [Checkov](https://www.checkov.io/) scans the step's playbooks for policy and compliance violations on `plan` and `provision`.

Images are tagged by the `ansible` package's major version (`massdrivercloud/provisioner-ansible:14`), plus `latest`.

## Configuration

| Key | Type | Default | Description |
|-|-|-|-|
| `inventory` | object | | The hosts to run against, in Ansible's [YAML/JSON inventory format](https://docs.ansible.com/ansible/latest/inventory_guide/intro_inventory.html). Without one, the playbook runs against `localhost`. |
| `ssh.private_key` | string | | SSH private key for connecting to the inventory's hosts. Host keys are accepted on first connect. |
| `checkov.enable` | boolean | `true` | Runs Checkov. |
| `checkov.quiet` | boolean | `true` | Shows only failed checks (`--quiet`). |
| `checkov.halt_on_failure` | boolean | `false` | Fails the deployment on a failed check (drops `--soft-fail`). |

For example, a step that configures a VM from the bundle's `vm` dependency:

```yaml massdriver.yaml
steps:
  - path: src
    provisioner: ansible
    config:
      inventory: '{all: {hosts: {vm: {ansible_host: .dependencies.vm.public_ip, ansible_user: "ubuntu"}}}}'
      ssh:
        private_key: .dependencies.vm.ssh.private_key
```

## Inputs

The provisioner passes `params.json` and `connections.json` to `ansible-playbook` unchanged, as extra vars. Each param and each dependency is a variable of the same name:

```yaml playbook.yml
- hosts: all
  become: true
  tasks:
    - name: Install packages
      ansible.builtin.apt:
        name: "{{ packages }}"   # a param
    - name: Configure the database URL
      ansible.builtin.template:
        src: app.env.j2
        dest: /etc/app.env
      vars:
        db_host: "{{ database.authentication.hostname }}"   # a dependency
```

To reshape a value, use `vars` or `set_fact`.

## Resources

After a `provision`, the provisioner publishes the step's resources with jq templates. Each template renders one resource named in the bundle's `resources` block. Templates come from, in priority order:

1. `steps[].resources.<name>.template` in `massdriver.yaml`
2. `resource_<name>.jq` in the step directory
3. `artifact_<name>.jq` in the step directory (legacy)

A template reads this object and must return exactly one JSON object:

```json
{
  "params": {},
  "connections": {},
  "envs": {},
  "secrets": {},
  "outputs": {}
}
```

Ansible has no outputs of its own, so `outputs` holds the data the playbook records with [`set_stats`](https://docs.ansible.com/ansible/latest/collections/ansible/builtin/set_stats_module.html):

```yaml playbook.yml
- name: Publish outputs
  ansible.builtin.set_stats:
    aggregate: false
    data:
      hostname: "{{ ansible_host }}"
      port: 5432
```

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
  specs: {rdbms: {engine: "postgresql", version: .params.version}}
}
```

Use `aggregate: false` so that setting a key again replaces its value. By default, `set_stats` merges dicts and adds or concatenates other values.

On `decommission`, the provisioner deletes the resources that the step has templates for.
