#!/usr/bin/env python3
"""json-schema-check.py: validate a JSON document against the small JSON Schema subset schemas/ uses.

    tools/json-schema-check.py SCHEMA [FILE]     # FILE, or stdin when it is absent

The subset: type (a name, or a list of names with "null"), enum, const, pattern, required,
properties, patternProperties, additionalProperties (only false), items (one schema) and minimum; $schema, $id, title
and description are allowed and ignored. Any other keyword, or a value of the wrong kind for one,
is a schema outside the subset. Stdlib only.

Exit 0 = valid and silent, 1 = invalid (one line per error on stdout: its JSON path and the rule
broken, never the value, so a hostile document's text is not echoed), 2 = usage, an unreadable file
or JSON (NaN, Infinity, an overflowing number, a repeated key and a document nested too deeply
count as unreadable), or a schema outside the subset (the message goes to stderr).
"""
import json
import re
import sys

IGNORED = {"$schema", "$id", "title", "description"}
KEYWORDS = {"type", "enum", "const", "pattern", "required", "properties", "patternProperties",
            "additionalProperties", "items", "minimum"}
TYPES = {"object", "array", "string", "integer", "number", "boolean", "null"}


class Outside(Exception):
    """The schema uses something the subset does not implement."""


def is_type(value, name):
    if name == "null":
        return value is None
    if name == "boolean":
        return isinstance(value, bool)
    if name == "integer":
        return isinstance(value, int) and not isinstance(value, bool)
    if name == "number":
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    return isinstance(value, {"object": dict, "array": list, "string": str}[name])


def dollars(pattern):
    """Return (the pattern ends in an unescaped $, a $ anywhere else outside a class is unescaped)."""
    final, other, i, in_class = False, False, 0, False
    while i < len(pattern):
        c = pattern[i]
        if c == "\\":
            i += 2
            continue
        if in_class:
            in_class = c != "]"
        elif c == "[":
            in_class = True
        elif c == "$":
            if i == len(pattern) - 1:
                final = True
            else:
                other = True
        i += 1
    return final, other


def anchored(pattern):
    """Python's $ also matches before a final newline; JSON Schema's does not."""
    if dollars(pattern)[0]:
        return pattern[:-1] + r"\Z"
    return pattern


def check_pattern(pattern, where):
    if dollars(pattern)[1]:
        raise Outside(f"{where}: a $ anywhere but the end of a pattern is outside the subset")
    try:
        re.compile(anchored(pattern))
    except re.error:
        raise Outside(f"{where}: pattern does not compile") from None


def reject_constant(name):
    raise ValueError("not JSON: " + name)


def finite_float(text):
    value = float(text)
    if value in (float("inf"), float("-inf")):
        raise ValueError("number out of range")
    return value


def no_duplicates(pairs):
    out = {}
    for key, val in pairs:
        if key in out:
            raise ValueError("duplicate key")
        out[key] = val
    return out


def load(f):
    """json.load, strictly: no NaN or Infinity, no overflowing number, no repeated object key."""
    return json.load(f, parse_constant=reject_constant, parse_float=finite_float,
                     object_pairs_hook=no_duplicates)


def check_schema(schema, where="#"):
    if not isinstance(schema, dict):
        raise Outside(f"{where}: a schema must be an object")
    for key, val in schema.items():
        if key in IGNORED:
            continue
        if key not in KEYWORDS:
            raise Outside(f"{where}: keyword '{key}' is outside the subset")
        if key == "type":
            names = val if isinstance(val, list) else [val]
            if not names or any(not isinstance(n, str) or n not in TYPES for n in names):
                raise Outside(f"{where}: bad type")
        elif key == "enum" and not isinstance(val, list):
            raise Outside(f"{where}: enum must be a list")
        elif key == "pattern":
            if not isinstance(val, str):
                raise Outside(f"{where}: pattern must be a string")
            check_pattern(val, where)
        elif key == "required":
            if not isinstance(val, list) or any(not isinstance(k, str) for k in val):
                raise Outside(f"{where}: required must be a list of names")
        elif key == "properties":
            if not isinstance(val, dict):
                raise Outside(f"{where}: properties must be an object")
            for name, sub in val.items():
                check_schema(sub, f"{where}/properties/{name}")
        elif key == "patternProperties":
            if not isinstance(val, dict):
                raise Outside(f"{where}: patternProperties must be an object")
            for pat, sub in val.items():
                check_pattern(pat, where)
                check_schema(sub, f"{where}/patternProperties")
        elif key == "additionalProperties":
            if val is not False:
                raise Outside(f"{where}: additionalProperties is only supported as false")
        elif key == "items":
            check_schema(val, f"{where}/items")
        elif key == "minimum" and (not isinstance(val, (int, float)) or isinstance(val, bool)):
            raise Outside(f"{where}: minimum must be a number")


def validate(value, schema, path, errors):
    if "type" in schema:
        names = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
        if not any(is_type(value, n) for n in names):
            errors.append(f"{path}: type")
            return
    if "const" in schema and (value != schema["const"] or type(value) is not type(schema["const"])):
        errors.append(f"{path}: const")
    if "enum" in schema and not any(value == e and type(value) is type(e) for e in schema["enum"]):
        errors.append(f"{path}: enum")
    if "pattern" in schema and isinstance(value, str) and not re.search(anchored(schema["pattern"]), value):
        errors.append(f"{path}: pattern")
    if "minimum" in schema and is_type(value, "number") and value < schema["minimum"]:
        errors.append(f"{path}: minimum")
    if isinstance(value, dict):
        props = schema.get("properties", {})
        for key in schema.get("required", []):
            if key not in value:
                errors.append(f"{path}: required {key}")
        pats = schema.get("patternProperties", {})
        open_key = False
        for key, val in value.items():
            if key in props:
                continue
            subs = [sub for pat, sub in pats.items() if re.search(anchored(pat), key)]
            open_key = open_key or not subs
            for sub in subs:
                validate(val, sub, f"{path}.*", errors)
        if open_key and schema.get("additionalProperties") is False:
            errors.append(f"{path}: additionalProperties")
        for key, sub in props.items():
            if key in value:
                validate(value[key], sub, f"{path}.{key}", errors)
    if isinstance(value, list) and "items" in schema:
        for i, item in enumerate(value):
            validate(item, schema["items"], f"{path}[{i}]", errors)


def main(argv):
    if len(argv) not in (2, 3):
        print("usage: json-schema-check.py SCHEMA [FILE]", file=sys.stderr)
        return 2
    try:
        with open(argv[1], encoding="utf-8") as f:
            schema = load(f)
        check_schema(schema)
    except Outside as e:
        print(f"json-schema-check: schema outside the supported subset: {e}", file=sys.stderr)
        return 2
    except (OSError, ValueError, RecursionError):
        print("json-schema-check: cannot read the schema", file=sys.stderr)
        return 2
    try:
        if len(argv) == 3:
            with open(argv[2], encoding="utf-8") as f:
                doc = load(f)
        else:
            doc = load(sys.stdin)
    except (OSError, ValueError, RecursionError):
        print("json-schema-check: cannot read the document as JSON", file=sys.stderr)
        return 2
    errors = []
    validate(doc, schema, "$", errors)
    if errors:
        print("\n".join(errors))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
