# Ansible Provisioner

> **Alpha:** this provisioner is in alpha. Its design, including its configuration, may change before it is stable.
>
> It isn't an official Massdriver provisioner, but you can use it by setting a step's `provisioner` to its image reference:
>
> ```yaml massdriver.yaml
> steps:
>   - path: src
>     provisioner: massdrivercloud/provisioner-ansible
> ```

Runs a step with [Ansible](https://www.ansible.com/). Source: [provisioner-ansible](https://github.com/massdriver-cloud/provisioner-ansible).

## Usage

Each step runs one Ansible playbook over SSH, usually to configure VMs that an earlier step of the same bundle created. It can also configure a VM from another bundle. The hosts come from an `ssh_authentication` connection or from the instance's stash (see [Hosts](#hosts)). Params and dependencies arrive as variables, and data the playbook records with `set_stats` becomes the step's resources.

Ansible keeps no state between runs. The playbook runs in full on every `provision`, so it should be idempotent. Ansible has no built-in destroy either. When the hosts are deleted by an earlier step, nothing needs undoing, and the step needs no `decommission.yml`.

## Structure

The step's `path` holds:

- `playbook.yml`, run on `plan` and `provision`.
- Optionally, `decommission.yml`, run on `decommission`, for changes that outlive the hosts.
- Optionally, `requirements.yml`, for roles and collections from Ansible Galaxy, and `ansible.cfg`.

Playbooks can also be named with `.yaml`.

## Actions

| Action | Runs |
|--------|------|
| `plan` | Checkov, then `ansible-playbook --check --diff playbook.yml` |
| `provision` | Checkov, `ansible-playbook playbook.yml`, then publishes [resources](#resources) |
| `decommission` | `ansible-playbook decommission.yml` if it exists, then deletes the step's resources |

When `requirements.yml` is present, `ansible-galaxy install -r requirements.yml` runs first.

When there are no [hosts](#hosts), `plan` runs Checkov and skips the playbook, because the hosts are usually created by an earlier step on `provision`. `provision` fails. `decommission` skips the playbook and deletes the step's resources.

`plan` runs in Ansible's [check mode](https://docs.ansible.com/ansible/latest/playbook_guide/playbooks_checkmode.html), which reports changes without making them. Modules that don't support check mode, such as `command` and `shell`, are skipped.

## Tooling

* [Ansible](https://docs.ansible.com/): the `ansible` community package, which includes `ansible-core` and the common collections.
* [Checkov](https://www.checkov.io/) scans the step's playbooks for policy and compliance violations on `plan` and `provision`.

Images are tagged by the `ansible` package's major version (`massdrivercloud/provisioner-ansible:14`), plus `latest`.

## Configuration

| Key | Type | Default | Description |
|-|-|-|-|
| `ssh_authentication` | object | | Overrides fields of the hosts: `hostname`, `user` or `private_key` (see [Hosts](#hosts)). |
| `checkov.enable` | boolean | `true` | Runs Checkov. |
| `checkov.quiet` | boolean | `true` | Shows only failed checks (`--quiet`). |
| `checkov.halt_on_failure` | boolean | `false` | Fails the deployment on a failed check (drops `--soft-fail`). |

### Hosts

Each host needs three fields, the same as in the [`ssh-authentication`](https://github.com/massdriver-cloud/artifact-definitions/blob/main/definitions/artifacts/ssh-authentication.json) resource type. Other fields are ignored.

| Field | Description |
|-|-|
| `hostname` | Address of the host. Also the host's name in the inventory, so it must be unique. |
| `user` | User to connect as. |
| `private_key` | SSH private key for the user. |

The provisioner takes its hosts from the first of these that has any:

1. **The `ssh_authentication` connection**, merged with the `ssh_authentication` config: one host, usually a VM from another bundle. The config alone can also supply a whole host.
2. **The instance stash entry `provisioner/ansible/hosts`**: one or more hosts that an earlier step of the bundle wrote, with the `ssh_authentication` config overriding the same fields on every host.

The stash entry is a JSON object with a `hosts` list. An OpenTofu step that creates VMs can write it with the [Massdriver provider](https://registry.terraform.io/providers/massdriver-cloud/massdriver/latest/docs/resources/stash_entry):

```hcl
resource "tls_private_key" "ssh" {
  algorithm = "ED25519"
}

resource "massdriver_stash_entry" "ansible_hosts" {
  instance = var.md_metadata.default_tags["md-instance"]
  key      = "provisioner/ansible/hosts"
  format   = "JSON"
  sensitive_value = jsonencode({
    hosts = [for vm in aws_instance.web : {
      hostname    = vm.public_ip
      user        = "ubuntu"
      private_key = tls_private_key.ssh.private_key_openssh
    }]
  })
}
```

The entry lists the hosts as they were at the last `provision`, so instances that an autoscaling group adds later are configured on the next deployment. On `decommission`, some of the listed hosts may be gone: set `ignore_unreachable: true` on the plays in `decommission.yml`.

### Inventory

The provisioner builds the inventory from the hosts and passes it with `-i`. Don't supply one: an inventory file in the step directory, or an `inventory` setting in `ansible.cfg`, isn't used. For the two VMs above, the inventory is:

```yaml
all:
  hosts:
    203.0.113.10:
      ansible_host: 203.0.113.10
      ansible_user: ubuntu
      ansible_ssh_private_key_file: ~/.ssh/hosts/host-0
    203.0.113.11:
      ansible_host: 203.0.113.11
      ansible_user: ubuntu
      ansible_ssh_private_key_file: ~/.ssh/hosts/host-1
```

| Host field | Inventory |
|-|-|
| `hostname` | The host's name (`inventory_hostname`) and `ansible_host` |
| `user` | `ansible_user` |
| `private_key` | Written to a file for `ansible_ssh_private_key_file` |

- **Targeting:** every host is in the `all` group, and there are no other groups, so plays use `hosts: all`.
- **Root:** `user` is usually a regular login, such as `ubuntu`. Use `become: true` for tasks that need root.
- **Host keys** are accepted on first connect.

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

### Outputs from several hosts

`set_stats` data isn't kept per host. When a play runs on several hosts and each sets the same key, the host that sets it last wins. To publish values from every host, set them once for the whole play:

```yaml playbook.yml
- name: Publish outputs
  ansible.builtin.set_stats:
    aggregate: false
    data:
      hostnames: "{{ ansible_play_hosts | map('extract', hostvars, 'ansible_host') | list }}"
  run_once: true
```

On `decommission`, the provisioner deletes the resources that the step has templates for.
