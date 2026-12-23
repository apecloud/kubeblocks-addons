# Copyright ApeCloud Co., Ltd. All Rights Reserved.
# SPDX-License-Identifier: LicenseRef-KubeBlocks-Enterprise

"""Execute the OceanBase configuration template with mocked KubeBlocks inputs."""

from pathlib import Path
import subprocess
import tempfile
import unittest


def render_config(data_gib, log_gib):
    template = (Path(__file__).resolve().parents[1] / "config/oceanbase-config.tpl").read_text()
    inputs = {
        "getContainerMemory ( index $.podSpec.containers 0 )": 8 << 30,
        "getContainerCPU ( index $.podSpec.containers 0 )": 4,
        'getComponentPVCSizeByName $.component "data-file"': data_gib << 30,
        'getComponentPVCSizeByName $.component "data-log"': log_gib << 30,
    }
    for call, value in inputs.items():
        template = template.replace(call, str(value))

    with tempfile.TemporaryDirectory() as directory:
        chart = Path(directory)
        (chart / "Chart.yaml").write_text("apiVersion: v2\nname: test\nversion: 0.1.0\n")
        (chart / "config.tpl").write_text(template)
        (chart / "templates").mkdir()
        (chart / "templates/config.yaml").write_text(
            "apiVersion: v1\nkind: ConfigMap\ndata:\n  oceanbase.conf: |-\n"
            '{{ tpl (.Files.Get "config.tpl") . | indent 4 }}\n'
        )
        output = subprocess.check_output(["helm", "template", "test", directory], text=True)
    return dict(line.strip().split("=", 1) for line in output.splitlines() if "=" in line)


class DatafileSizeTest(unittest.TestCase):
    def test_datafile_size(self):
        for size, expected in [(5, 1), (6, 1), (20, 14), (30, 23), (40, 32), (100, 85)]:
            with self.subTest(size=size):
                config = render_config(size, 20)
                self.assertEqual(config["datafile_size"], f"{expected}G")
                self.assertEqual(config["log_disk_size"], "17G")
                if size == 5:
                    continue  # A nonzero floor prevents hostPath auto-sizing only.
                # Use reported -m0 values for 20/30 GiB and estimate other sizes
                # with 2.5% overhead. Estimate -m5 with another 5% reserved.
                available = {20: 19.502, 30: 29.25}.get(size, size * 0.975)
                for reserved in (0, 0.05):
                    self.assertLess(expected, available - size * reserved - 4)

    def test_independent_log_disk(self):
        config = render_config(20, 40)
        self.assertEqual(config["datafile_size"], "14G")
        self.assertEqual(config["log_disk_size"], "34G")


if __name__ == "__main__":
    unittest.main()
