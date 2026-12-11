# Massdriver outputs callback plugin.
#
# Writes the data recorded with the `ansible.builtin.set_stats` module to the
# JSON file named by $MASSDRIVER_ANSIBLE_OUTPUTS_PATH when the playbook
# finishes. Resource templates read that file as `.outputs`.

from __future__ import annotations

import json
import os

from ansible.plugins.callback import CallbackBase

DOCUMENTATION = """
    name: massdriver_outputs
    type: aggregate
    short_description: Writes set_stats data to a JSON file for Massdriver
    description:
      - Writes the stats recorded by C(set_stats) to the file named by the
        MASSDRIVER_ANSIBLE_OUTPUTS_PATH environment variable.
"""


class CallbackModule(CallbackBase):
    CALLBACK_VERSION = 2.0
    CALLBACK_TYPE = "aggregate"
    CALLBACK_NAME = "massdriver_outputs"
    # Load automatically from the plugin path without being listed in callbacks_enabled.
    CALLBACK_NEEDS_ENABLED = False

    def v2_playbook_on_stats(self, stats):
        path = os.environ.get("MASSDRIVER_ANSIBLE_OUTPUTS_PATH")
        if not path:
            return

        outputs = (getattr(stats, "custom", None) or {}).get("_run", {})

        with open(path, "w", encoding="utf-8") as f:
            # default=str covers Ansible's tagged string types
            json.dump(outputs, f, indent=2, sort_keys=True, default=str)
