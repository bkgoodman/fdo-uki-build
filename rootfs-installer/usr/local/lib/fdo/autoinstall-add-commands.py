#!/usr/bin/env python3
"""Prepend late-commands to an autoinstall config: autoinstall-add-commands.py FILE CMD...

Used by the UKI (62fdo-autoinstall) to add its own steps, e.g. installing FDO-delivered
packages, so the operator's config does not have to. Accepts configs with or without the
top-level "autoinstall:" key.
"""
import sys

import yaml

path, cmds = sys.argv[1], sys.argv[2:]
with open(path) as f:
    doc = yaml.safe_load(f)
if not isinstance(doc, dict):
    sys.exit("autoinstall config is not a mapping")
root = doc["autoinstall"] if isinstance(doc.get("autoinstall"), dict) else doc
late = root.get("late-commands") or []
if not isinstance(late, list):
    sys.exit("late-commands is not a list")
root["late-commands"] = cmds + late
with open(path, "w") as f:
    yaml.safe_dump(doc, f, sort_keys=False, default_flow_style=False)
print("added %d late-command(s); %d in total" % (len(cmds), len(root["late-commands"])))
