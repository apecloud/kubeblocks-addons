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

"""Check the MariaDB parameter constraints shipped in the chart."""

import json
import re
import unittest

import generate_config_constraint as generator


class ConfigConstraintTest(unittest.TestCase):
    def test_generated_file_is_current(self):
        self.assertEqual(generator.OUTPUT.read_bytes(), generator.generate())

    def check_values(self, key, valid, invalid):
        cue = generator.OUTPUT.read_text(encoding="utf-8")
        field = re.search(rf'^\s*{key}\?: string & =~(".*")$', cue, re.MULTILINE)
        self.assertIsNotNone(field, key)
        pattern = json.loads(field.group(1))
        self.assertTrue(pattern.startswith("^(?i)") and pattern.endswith("$"))
        # Python 3.11+ requires global flags before the start anchor.
        compiled = re.compile("(?i)^" + pattern[5:])
        for expected, values in ((True, valid), (False, invalid)):
            for val in values:
                with self.subTest(key=key, value=val):
                    self.assertEqual(bool(compiled.fullmatch(val)), expected)
        self.assertIsNone(compiled.fullmatch(valid[0] + "\n"))

    def test_decimal_range(self):
        for low, high in [(0, 0), (42, 42), (4, 64), (95, 1002), (1201, 1234), (0, 2**64 - 1)]:
            pattern = re.compile(generator.decimal_range(low, high))
            for n in [*range(1250), low - 1, low, high - 1, high, high + 1]:
                self.assertEqual(bool(pattern.fullmatch(str(n))), low <= n <= high, (low, high, n))
            self.assertIsNone(pattern.fullmatch("0" + str(low)))

    def test_byte_size_bounds(self):
        metadata = generator.HACK / "mariadb_engine_metadata.json"
        params = json.loads(metadata.read_text(encoding="utf-8"))["parameters"]
        self.assertEqual(len(generator.BYTE_SIZE_PARAMETERS), 36)
        for key in sorted(generator.BYTE_SIZE_PARAMETERS):
            low, high = params[key]["min"], params[key]["max"]
            valid = [str(low), str(high)]
            invalid = [str(low - 1), str(high + 1), "0" + str(low), "0K", "0M", "0MB"]
            for unit, scale in [("K", 1024), ("M", 1024**2), ("G", 1024**3)]:
                first, last = max(1, -(-low // scale)), high // scale
                for suffix in (unit, unit.lower() + "b"):
                    if first <= last:
                        valid.extend([f"{first}{suffix}", f"{last}{suffix}"])
                    invalid.extend([f"{first - 1}{suffix}", f"{last + 1}{suffix}", f"0{first}{suffix}"])
            self.check_values(key, valid, invalid)

    def test_buffer_pool_upgrade(self):
        self.check_values(
            "innodb_buffer_pool_size",
            valid=["2097152", "2048K", "256M", "256MB", "256mb", "1GB", "268435456"],
            invalid=["2097151", "1M", "0", "128Mi", "0256M", "1T", "256M "],
        )

    def test_integer_bounds(self):
        lines = generator.OUTPUT.read_text(encoding="utf-8").splitlines()
        for key, low, high in [
            ("port", 0, 65535),
            ("rpl_semi_sync_master_timeout", 0, 4294967295),
            ("max_connections", 10, 100000),
            ("innodb_autoextend_increment", 1, 1000),
            ("myisam_data_pointer_size", 2, 7),
        ]:
            self.assertIn(f"\t{key}?: int & >={low} & <={high} @storeResource()", lines, key)

    def test_optimizer_switch(self):
        self.check_values(
            "optimizer_switch",
            valid=[
                "default", "DEFAULT", "default,index_merge=off",
                "DEFAULT,INDEX_MERGE=OFF", "index_merge=off,default",
                "index_merge=off,default,mrr=on", "index_merge=on,mrr=off",
                "duplicateweedout=default",
            ],
            invalid=[
                "default,default", "default,index_merge=off,default",
                "index_merge=off,default,default", "index_merge=off,default,mrr=on,default",
                "0", "1", "123", "", "index_merge=1", "index_merge=true",
                "unknown_flag=on", "default,", ",default", "index_merge=off,",
            ],
        )

    def test_optimizer_trace(self):
        self.check_values(
            "optimizer_trace",
            valid=[
                "default", "default,enabled=on", "enabled=off,default",
                "enabled=default",
            ],
            invalid=[
                "default,default", "default,enabled=on,default", "enabled=on,default,default",
                "enabled=on,default,enabled=off", "default,enabled=on,enabled=off",
                "enabled=on,enabled=off", "0", "1", "", "enabled=1", "enabled=true", "unknown=on",
            ],
        )

    def test_log_output(self):
        self.check_values(
            "log_output",
            valid=[
                "NONE", "FILE", "TABLE", "FILE,TABLE", "file,table", "ALL", "all", "All",
                "1", "2", "3", "4", "5", "6", "7",
            ],
            invalid=[
                "", "0", "8", "9", "15", "01", "ALL,FILE", "FILE,ALL",
                "INVALID", "FILE,", ",FILE",
            ],
        )

    def test_sql_mode(self):
        self.check_values(
            "sql_mode",
            valid=[
                "", "STRICT_TRANS_TABLES",
                "STRICT_TRANS_TABLES,ERROR_FOR_DIVISION_BY_ZERO,NO_AUTO_CREATE_USER,NO_ENGINE_SUBSTITUTION",
                "0", "2097152",
            ],
            invalid=[
                "ALL", "all", "All", "ALL,STRICT_TRANS_TABLES", "STRICT_TRANS_TABLES,ALL",
                "NONEXISTENT_MODE", "STRICT_TRANS_TABLES,", ",STRICT_TRANS_TABLES",
            ],
        )


if __name__ == "__main__":
    unittest.main()
