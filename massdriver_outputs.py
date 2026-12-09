# Massdriver outputs callback plugin.
#
# Captures data recorded with the `ansible.builtin.set_stats` module and writes
# it as JSON to $MASSDRIVER_ANSIBLE_OUTPUTS_PATH when the playbook finishes.
# The provisioner hands that file to `xo resource provision`, where it is
# available to resource templates as `.outputs`.
#
#   - Stats set without `per_host` (the default) are written at the top level.
#   - Stats set with `per_host: true` are written under `.hosts.<inventory_hostname>`.
#
# The plugin is a no-op when MASSDRIVER_ANSIBLE_OUTPUTS_PATH is unset, so it is
# harmless when the playbook is run outside of Massdriver.

from __future__ import annotations

import json
import os

from ansible.plugins.callback import CallbackBase

DOCUMENTATION = """
    name: massdriver_outputs
    type: aggregate
    short_description: Writes set_stats data to a JSON file for Massdriver
    description:
      - Writes the custom stats recorded by C(set_stats) to the file named by
        the MASSDRIVER_ANSIBLE_OUTPUTS_PATH environment variable.
"""

OUTPUTS_ENV = "MASSDRIVER_ANSIBLE_OUTPUTS_PATH"


class CallbackModule(CallbackBase):
    CALLBACK_VERSION = 2.0
    CALLBACK_TYPE = "aggregate"
    CALLBACK_NAME = "massdriver_outputs"
    # Load automatically from the plugin path without being listed in callbacks_enabled.
    CALLBACK_NEEDS_ENABLED = False

    def v2_playbook_on_stats(self, stats):
        path = os.environ.get(OUTPUTS_ENV)
        if not path:
            return

        custom = getattr(stats, "custom", None) or {}
        outputs = dict(custom.get("_run", {}))

        per_host = {host: data for host, data in custom.items() if host != "_run"}
        if per_host:
            if "hosts" in outputs:
                self._display.warning(
                    "massdriver_outputs: a global set_stats key named 'hosts' is being "
                    "overwritten by per_host stats; rename the global key."
                )
            outputs["hosts"] = per_host

        with open(path, "w", encoding="utf-8") as f:
            # Values may be Ansible's tagged str/dict subclasses; default=str
            # covers anything else json can't serialize natively.
            json.dump(outputs, f, indent=2, sort_keys=True, default=str)
