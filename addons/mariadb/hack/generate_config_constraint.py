#!/usr/bin/env python3
# Copyright (C) 2026 ApeCloud Co., Ltd
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""Generate the MariaDB ParametersDefinition schema from the engine snapshot."""

import argparse
import json
from pathlib import Path
import re
import sys

HACK = Path(__file__).resolve().parent
CONFIG = HACK.parent / "config"
OUTPUT = CONFIG / "mariadb-config-constraint.cue"

# Only settings measured in bytes accept unit suffixes (not all *_size settings).
BYTE_SIZE_PARAMETERS = {
    "binlog_cache_size", "binlog_stmt_cache_size", "bulk_insert_buffer_size",
    "group_concat_max_len", "innodb_buffer_pool_size", "innodb_log_buffer_size",
    "innodb_log_file_size", "innodb_page_size", "join_buffer_size", "join_buffer_space_limit",
    "key_buffer_size", "key_cache_block_size", "max_allowed_packet", "max_heap_table_size",
    "max_length_for_sort_data", "max_relay_log_size", "max_sort_length", "myisam_mmap_size",
    "myisam_sort_buffer_size", "net_buffer_length", "optimizer_trace_max_mem_size",
    "preload_buffer_size", "query_alloc_block_size", "query_cache_limit",
    "query_cache_min_res_unit", "query_cache_size", "query_prealloc_size",
    "range_alloc_block_size", "read_buffer_size", "read_rnd_buffer_size",
    "slave_max_allowed_packet", "sort_buffer_size", "thread_stack", "tmp_table_size",
    "transaction_alloc_block_size", "transaction_prealloc_size",
}
INTEGER_BOUNDS = {
    "port": (0, 65535),  # MariaDB 10.6 declared UINT_MAX32 for the TCP port.
    "rpl_semi_sync_master_timeout": (0, 4294967295),  # Enforced by seed-replication-mode-overrides.sh.
}


def read_scope() -> tuple[set[str], set[str]]:
    """Read the three flat YAML lists used by the chart's reconfigure actions."""
    keys, dynamic = set(), set()
    section = None
    path = CONFIG / "mariadb-config-effect-scope.yaml"
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.partition("#")[0].strip()
        if not line:
            continue
        if line in ("staticParameters:", "dynamicParameters:", "immutableParameters:"):
            section = line
            continue
        if not section or not line.startswith("- "):
            raise ValueError(f"{path.name}: unexpected scope entry {line!r}")
        key = line[2:].strip()
        keys.add(key)
        if section == "dynamicParameters:":
            dynamic.add(key)
    return keys, dynamic


def template_keys(path: Path) -> set[str]:
    # Only keys matter. Replication and semisync load two plugins with the same key.
    keys = set()
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith(("#", ";", "[")):
            continue
        key, sep, _ = line.partition("=")
        if not sep:
            raise ValueError(f"{path.name}: expected key = value, got {line!r}")
        keys.add(key.strip())
    return keys


def decimal_range(low: int, high: int) -> str:
    """Match canonical decimal integers in the inclusive range, without anchors."""
    def same_width(a: str, b: str) -> str:
        if a == b:
            return a
        if a[0] == b[0]:
            return a[0] + same_width(a[1:], b[1:])

        # Only the two partial edge blocks need recursion.
        first, last = int(a[0]), int(b[0])
        n = len(a) - 1
        parts = []
        if a[1:] != "0" * n:
            parts.append(a[0] + same_width(a[1:], "9" * n))
            first += 1
        if b[1:] != "9" * n:
            parts.append(b[0] + same_width("0" * n, b[1:]))
            last -= 1
        if first <= last:
            digit = str(first) if first == last else f"[{first}-{last}]"
            parts.append(digit + (f"[0-9]{{{n}}}" if n else ""))
        return "(" + "|".join(parts) + ")"

    a, b = str(low), str(high)
    if len(a) == len(b):
        return same_width(a, b)
    parts = [same_width(a, "9" * len(a))]
    if len(a) + 1 < len(b):
        parts.append(f"[1-9][0-9]{{{len(a)},{len(b) - 2}}}")
    parts.append(same_width("1" + "0" * (len(b) - 1), b))
    return "(" + "|".join(parts) + ")"


def byte_size_pattern(low: int, high: int) -> str:
    parts = [decimal_range(low, high)]
    for unit, scale in [("k", 1024), ("m", 1024**2), ("g", 1024**3)]:
        # The dynamic action's expr multiplication reports failure for suffixed zero.
        first = max(1, (low + scale - 1) // scale)
        last = high // scale
        if first <= last:
            parts.append(f"{decimal_range(first, last)}{unit}b?")
    return "^(?i)(" + "|".join(parts) + ")$"


def constraint(key: str, param: dict, dynamic: bool) -> str:
    kind = param["kind"]
    if kind == "bool":
        # The dynamic action quotes non-numeric values in SET GLOBAL.
        values = "0|1|on|off" if dynamic else "0|1|on|off|true|false"
        return f'string & =~"^(?i)({values})$"'
    if kind in ("enum", "set", "flagset"):
        values = param["values"]
        names = "|".join(re.escape(name) for name in values)
        if kind == "enum":
            indices = "|".join(str(i) for i in range(len(values)))
            pattern = f"{indices}|{names}"
        elif kind == "set":
            members = f"({names})(,({names}))*"
            if key == "log_output":
                # MariaDB requires a nonempty set or a nonzero three-bit mask.
                pattern = f"all|{members}|[1-7]"
            else:
                # Reject sql_mode=ALL: my_getopt prefix-matches ALLOW_INVALID_DATES on startup.
                pattern = f"$|{members}|[0-9]+"
        else:
            flag = f"({names})=(on|off|default)"
            if len(values) == 1:
                pattern = f"default(,{flag})?|{flag}(,default)?"
            else:
                # A standalone default may appear once, anywhere in the list.
                pattern = f"default(,{flag})*|{flag}(,{flag})*(,default(,{flag})*)?"
        return "string & =~" + json.dumps(f"^(?i)({pattern})$")
    if kind == "int":
        low, high = INTEGER_BOUNDS.get(key, (param["min"], param["max"]))
        if key in BYTE_SIZE_PARAMETERS:
            return "string & =~" + json.dumps(byte_size_pattern(low, high))
        return f"int & >={low} & <={high} @storeResource()"
    if kind == "double":
        return f'number & >={param["min"]} & <={param["max"]}'
    if kind == "charset":
        return 'string & =~"^[A-Za-z0-9_]+$"'
    if kind == "non_empty_string":
        return 'string & =~"^.+$"'
    if kind == "string":
        return "string"
    raise ValueError(f"{key}: unsupported parameter kind {kind!r}")


def generate() -> bytes:
    metadata = HACK / "mariadb_engine_metadata.json"
    params = json.loads(metadata.read_text(encoding="utf-8"))["parameters"]
    excluded = {key for key, param in params.items() if param["kind"] == "excluded"}
    configurable = params.keys() - excluded
    scope, dynamic = read_scope()
    unknown = scope - params.keys()
    if unknown:
        raise ValueError(f"effect scope keys missing from metadata: {sorted(unknown)}")
    for path in sorted(CONFIG.glob("*.tpl")):
        keys = template_keys(path)
        if keys - configurable:
            raise ValueError(f"{path.name}: unknown or excluded keys: {sorted(keys - configurable)}")
    if len(configurable) != 236 or len(excluded) != 14:
        raise ValueError(f"expected 236 configurable / 14 excluded, got "
                         f"{len(configurable)} / {len(excluded)}")

    lines = [
        "// Code generated by hack/generate_config_constraint.py; DO NOT EDIT.",
        "#MariaDBParameter: {",
    ]
    for key in sorted(configurable):
        rule = constraint(key, params[key], key in dynamic)
        lines.append(f"\t{key}?: {rule}")
    # Keep INI sections open without adding a wildcard to KB's OpenAPI lookup.
    lines.extend(["\t...", "}", "[SectionName=_]: #MariaDBParameter", ""])
    return "\n".join(lines).encode("utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="fail on drift without writing")
    args = parser.parse_args()
    try:
        content = generate()
        if args.check:
            if OUTPUT.read_bytes() != content:
                raise ValueError(f"{OUTPUT.name} is stale. Run {Path(__file__).name} to regenerate.")
        else:
            OUTPUT.write_bytes(content)
    except (OSError, ValueError, KeyError) as err:
        print(err, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
