#!/usr/bin/env python3
"""
Print a Kubernetes Secret (JSON) made from a .env file.

    env_to_secret.py NAME ENV_FILE [--drop KEY]... [--set KEY=VALUE]...

--drop leaves out keys the ConfigMap decides instead (envFrom lets a Secret
override a ConfigMap, so they must not be in both). --set adds or replaces a
key. Values are read the way the applications read them, quotes and spaces
around "=" included, which `kubectl create secret --from-env-file` does not.
"""

import argparse
import json
import sys

from dotenv import dotenv_values

parser = argparse.ArgumentParser()
parser.add_argument("name")
parser.add_argument("env_file")
parser.add_argument("--drop", action="append", default=[])
parser.add_argument("--set", action="append", default=[], dest="extra")
args = parser.parse_args()

values = {
    key: value
    for key, value in dotenv_values(args.env_file).items()
    if value is not None and key not in args.drop
}

for item in args.extra:
    key, _, value = item.partition("=")
    values[key] = value

json.dump(
    {
        "apiVersion": "v1",
        "kind": "Secret",
        "metadata": {"name": args.name},
        "type": "Opaque",
        "stringData": values,
    },
    sys.stdout,
)
print(file=sys.stderr)
print(f"{args.name}: {len(values)} keys", file=sys.stderr)
