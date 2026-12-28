#!/usr/bin/env python3
"""Validate observed installed-release evidence independently of Python optimization."""
import json
from pathlib import Path
import re
import sys
import tomllib


def unique_fields(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON field {key}")
        result[key] = value
    return result


def check(kind, path, expected):
    raw = Path(path).read_text()
    if kind == "receipt":
        record = tomllib.loads(raw)
        required = {
            "oracle-version": expected,
            "host": "claude",
            "principal": "claude-code",
            "source": "release" if expected == "2026.10.2" else "local",
            "plugin-snapshot": "../../../plugins/" + expected,
        }
        if any(record.get(key) != value for key, value in required.items()):
            raise ValueError("receipt identity differs from the selected pack")
        if re.fullmatch("[0-9a-f]{64}", record.get("plugin-blake3", "")) is None:
            raise ValueError("receipt plugin digest is invalid")
        return
    record = json.loads(raw, object_pairs_hook=unique_fields)
    if not isinstance(record, dict):
        raise ValueError("JSON evidence must be an object")
    if kind == "state":
        if record.get("state") != expected:
            raise ValueError(f"runtime did not reach {expected}")
    elif kind == "hook":
        decision = record.get("decision")
        if (type(record.get("schema_version")) is not int
                or record["schema_version"] != 1
                or record.get("event") != "user_prompt_submit"
                or not isinstance(decision, dict)
                or decision.get("skip") is not False):
            raise ValueError("hook did not return the expected live allow response")
    else:
        raise ValueError("unknown evidence check")


if __name__ == "__main__":
    check(*sys.argv[1:])
