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

"""Check the MariaDB set and flagset patterns shipped in the chart."""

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
