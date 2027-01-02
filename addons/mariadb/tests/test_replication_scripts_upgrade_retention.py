# Copyright (C) 2027 ApeCloud Co., Ltd
# SPDX-License-Identifier: Apache-2.0

"""Exercise Helm lookup offline against a local ConfigMap API."""
import json
import re
import shutil
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

CHART = Path(__file__).resolve().parents[1]
LEGACY = "mariadb-replication-scripts-1-2-0-alpha-26"
PATH = f"/api/v1/namespaces/db/configmaps/{LEGACY}"


class ReplicationRetentionTest(unittest.TestCase):
    def test_retention(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            chart = shutil.copytree(CHART, root / "mariadb")
            # Limit discovery to core v1, without requiring any KubeBlocks CRDs.
            for template in (chart / "templates").glob("*.yaml"):
                if template.name != "configmap-scripts-replication.yaml":
                    template.unlink()
            shutil.copytree(CHART.parent / "kblib", root / "kblib")
            subprocess.run(["helm", "dependency", "build", "--skip-refresh", chart], check=True)

            responses = {
                "/version": {"major": "1", "minor": "30", "gitVersion": "v1.30.0"},
                "/api": {"kind": "APIVersions", "versions": ["v1"]},
                "/apis": {"kind": "APIGroupList", "groups": []},
                "/api/v1": {"kind": "APIResourceList", "groupVersion": "v1", "resources": [
                    {"kind": "ConfigMap", "name": "configmaps", "namespaced": True, "verbs": ["get"]}
                ]},
            }
            queries = []

            class API(BaseHTTPRequestHandler):
                def log_message(self, *args):
                    pass

                def do_GET(self):
                    path = self.path.partition("?")[0]
                    if "/configmaps" in path:
                        queries.append(path)
                    self.send_response(200 if path in responses else 404)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(json.dumps(responses.get(path, {
                        "kind": "Status", "apiVersion": "v1", "status": "Failure",
                        "reason": "NotFound", "code": 404,
                    })).encode())

            server = HTTPServer(("127.0.0.1", 0), API)
            self.addCleanup(server.server_close)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            self.addCleanup(server.shutdown)
            config = root / "kubeconfig"
            config.write_text(json.dumps({
                "apiVersion": "v1", "kind": "Config", "current-context": "test",
                "contexts": [{"name": "test", "context": {"cluster": "local"}}],
                "clusters": [{"name": "local", "cluster": {
                    "server": f"http://127.0.0.1:{server.server_port}"}}],
            }))
            config.chmod(0o600)
            manifest = chart / "Chart.yaml"
            source = manifest.read_text()
            version = re.search(r"^version: (.+)$", source, re.M)[1]
            old = {"old.sh": "  echo old\n\texit 0\n\n", "empty": ""}
            for upgrade, current, data in (
                (False, version, old),
                (True, version, None),
                (True, version, old),
                (True, version, {}),
                (True, "1.2.0-alpha.26", old),
            ):
                with self.subTest(upgrade=upgrade, current=current, data=data):
                    manifest.write_text(source.replace(f"version: {version}", f"version: {current}"))
                    queries.clear()
                    responses.pop(PATH, None)
                    if data is not None:
                        responses[PATH] = {"apiVersion": "v1", "kind": "ConfigMap",
                                           "metadata": {"name": LEGACY, "namespace": "db"}, "data": data}
                    cmd = ["helm", "template", "test", chart, "--namespace", "db", "--kubeconfig",
                           config, "--dry-run=server", "--disable-openapi-validation"]
                    if upgrade:
                        cmd.append("--is-upgrade")
                    output = subprocess.check_output(cmd, text=True, timeout=30)
                    name = "mariadb-replication-scripts-" + current.replace(".", "-")
                    lookup = upgrade and name != LEGACY
                    # Helm may also check ownership of the current object on install.
                    self.assertEqual(queries.count(PATH), int(lookup))
                    docs = output.split("\n---\n")
                    retained = lookup and data is not None
                    self.assertEqual(len(docs), 2 if retained else 1)
                    for doc in docs:
                        self.assertIn("\n  namespace: db\n", doc)
                        self.assertRegex(doc, r"\n  annotations:\s+helm\.sh/resource-policy: keep\n")
                    self.assertIn(f"\n  name: {name}\n", docs[0])
                    self.assertIn("\n  replication-entrypoint.sh: |-", docs[0])
                    if retained:
                        self.assertIn(f"\n  name: {LEGACY}\n", docs[1])
                        self.assertEqual(json.loads(docs[1].split("\ndata: ", 1)[1]), data)
