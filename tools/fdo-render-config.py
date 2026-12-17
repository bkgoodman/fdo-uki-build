#!/usr/bin/env python3
"""Fill in the setting placeholders of an install config, as an FDO Owner does before delivery
(fdo-sim fsim-repository/fdo-image-bundle.md, "Settings (placeholders)"):

  {{key}}  {{key|default}}  {{key|default|opt1|opt2}}  {{key||opt1|opt2}}

Usage: fdo-render-config.py [--set key=value ...] [--mime TYPE] [--list] IN [OUT]
  --set        a device value (repeatable); also FDO_SETTINGS="key=value,key=value"
  --mime       file MIME type, for escaping (default: from the extension: .json -> JSON, .xml -> XML)
  --list       print the placeholders (key, default, options) and exit
Exits 1 (and writes nothing) if a placeholder has no value and no default, or a value is invalid.
"""
import argparse, json, os, re, sys

PH = re.compile(r"\{\{\s*([a-z][a-z0-9_.-]*)\s*(?:\|([^{}]*))?\}\}")
PLAIN = re.compile(r"^[A-Za-z0-9 ._:/@+,=-]{0,256}$")
RULES = {
    "hostname": lambda v: len(v) <= 253 and all(re.fullmatch(r"[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?", l) for l in v.rstrip(".").split(".")),
    "timezone": lambda v: re.fullmatch(r"[A-Za-z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+){0,2}", v),
    "locale": lambda v: re.fullmatch(r"[a-z]{2,3}(_[A-Z]{2})?(\.[A-Za-z0-9-]+)?(@[a-z]+)?", v),
    "language": lambda v: re.fullmatch(r"[a-z]{2,3}([_-][A-Z]{2})?", v),
    "keyboard": lambda v: re.fullmatch(r"[a-z0-9][a-z0-9_.-]{0,31}", v),
    "ntp-server": lambda v: re.fullmatch(r"[A-Za-z0-9.:-]{1,253}", v),
}


def keys(text):
    out = {}
    for m in PH.finditer(text):
        if m.group(1) == "ssh_authorized_keys" or m.group(1) in out:
            continue
        parts = [p.strip() for p in (m.group(2) or "").split("|")]
        out[m.group(1)] = {"default": parts[0], "options": [p for p in parts[1:] if p]}
    return out


def escape(mime, v):
    m = mime.lower()
    if "json" in m:
        return json.dumps(v)[1:-1]
    if "xml" in m:
        return v.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;").replace("'", "&apos;")
    return v


def render(text, mime, values):
    defs, errors = keys(text), []

    def fill(m):
        k = m.group(1)
        if k == "ssh_authorized_keys":
            return m.group(0)
        d = defs[k]
        v = values.get(k) or d["default"]
        if not v:
            errors.append(f"{k}: no value and no default (use --set {k}=...)")
            return ""
        ok = v in d["options"] if d["options"] else bool(RULES.get(k, PLAIN.fullmatch)(v))
        if not ok:
            errors.append(f"{k}: invalid value {v!r}" + (f" (options: {', '.join(d['options'])})" if d["options"] else ""))
            return ""
        return escape(mime, v)

    return PH.sub(fill, text), errors


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--set", action="append", default=[])
    ap.add_argument("--mime", default="")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("input")
    ap.add_argument("output", nargs="?")
    a = ap.parse_args()
    text = open(a.input, encoding="utf-8").read()
    if a.list:
        for k, d in keys(text).items():
            print(k, "default=" + (d["default"] or "-"), ("options=" + ",".join(d["options"])) if d["options"] else "")
        return 0
    values = {}
    for kv in [s for s in os.environ.get("FDO_SETTINGS", "").split(",") if s] + a.set:
        k, _, v = kv.partition("=")
        values[k.strip()] = v.strip()
    mime = a.mime or ("application/json" if a.input.endswith(".json") else "application/xml" if a.input.endswith(".xml") else "text/plain")
    out, errors = render(text, mime, values)
    if errors:
        for e in errors:
            print("fdo-render-config: " + e, file=sys.stderr)
        return 1
    if a.output:
        open(a.output, "w", encoding="utf-8").write(out)
    else:
        sys.stdout.write(out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
