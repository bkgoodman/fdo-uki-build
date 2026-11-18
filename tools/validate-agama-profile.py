#!/usr/bin/env python3
"""Validate Agama profiles against the schemas shipped in an Agama live root.

Usage: validate-agama-profile.py <schema-dir> <profile.json>...
<schema-dir> is /usr/share/agama/schema from the live root (the Agama CLI
cannot validate offline). Needs python3-jsonschema (with referencing).
"""
import json
import pathlib
import sys

from jsonschema import validators
from referencing import Registry, Resource
from referencing.jsonschema import DRAFT202012

schema_dir = pathlib.Path(sys.argv[1])
registry = Registry()
for f in schema_dir.glob("*.schema.json"):
    schema = json.loads(f.read_text())
    resource = Resource.from_contents(schema, default_specification=DRAFT202012)
    registry = registry.with_resource(f.name, resource)
    if "$id" in schema:
        registry = registry.with_resource(schema["$id"], resource)
root = json.loads((schema_dir / "profile.schema.json").read_text())
validator = validators.validator_for(root)(root, registry=registry)
rc = 0
for path in sys.argv[2:]:
    errors = list(validator.iter_errors(json.load(open(path))))
    print(path, "OK" if not errors else "INVALID")
    for e in errors[:5]:
        print("  ", list(e.path), e.message[:200])
    rc |= bool(errors)
sys.exit(rc)
