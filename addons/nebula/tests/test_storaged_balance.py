"""Run offline with python3 -m unittest discover -s addons/nebula/tests."""
import json
import os
from pathlib import Path
import runpy
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
HOSTS = [f"storage-{i}.storage-headless.ns.svc.cluster.local" for i in range(5)]
TARGET = HOSTS[3]
RETAINED = ",".join(HOSTS[:3])
REMOVE = f'USE a; SUBMIT JOB BALANCE DATA REMOVE "{TARGET}":9779'


def result(*rows, success=True):
    response = Mock()
    response.is_succeeded.return_value = success
    response.error_msg.return_value = "query failed"
    response.rows.return_value = [
        SimpleNamespace(values=[Mock(**{"get_sVal.return_value": v.encode()})
                                if isinstance(v, str) else v for v in row])
        for row in rows
    ]
    response.row_values.side_effect = rows.__getitem__
    return response


def number(value):
    return Mock(**{"as_int.return_value": value})


def job(status):
    return result([1, None, Mock(**{"as_string.return_value": status})])


class StoragedBalanceTest(unittest.TestCase):
    def setUp(self):
        self.hosts = [(TARGET, 9779, "ONLINE"), (HOSTS[0], 9779, "ONLINE"),
                      (HOSTS[1], 9779, "ONLINE"), (HOSTS[2], 9779, "OFFLINE"),
                      ("Total", None, None)]
        self.responses = {
            "SHOW SPACES": result(["a"]),
            "show hosts": result(*self.hosts),
            "DESCRIBE SPACE a": result([1, "a", 20, number(3)]),
            REMOVE: result([number(1)]),
            "use a;SHOW JOB 1": job("RUNNING"),
            f'DROP HOSTS "{TARGET}":9779': result(),
            "SUBMIT JOB BALANCE LEADER": result(),
        }
        self.execute = Mock(side_effect=self.responses.__getitem__)
        self.api = Mock()
        self.api.read_namespaced_config_map.return_value.data = {}

    def run_script(self, name, expected, **extra_env):
        self.execute.reset_mock()
        net = Mock()
        net.ConnectionPool.return_value.get_session.return_value.execute = self.execute
        k8s = Mock()
        k8s.client.CoreV1Api.return_value = self.api
        k8s.client.V1ConfigMap = SimpleNamespace
        modules = {"nebula3.gclient.net": net, "nebula3.Config": Mock(), "kubernetes": k8s}
        env = {"CLUSTER_NAME": "test", "CLUSTER_NAMESPACE": "ns", "COMPONENT_NAME": "storage",
               "KB_LEAVE_MEMBER_POD_NAME": "storage-3", **extra_env}
        with patch.dict(sys.modules, modules), patch.dict(os.environ, env, clear=True), \
                patch("time.sleep"), self.assertLogs(), self.assertRaises(SystemExit) as exit_info:
            runpy.run_path(str(SCRIPTS / name), run_name="__main__")
        self.assertEqual(exit_info.exception.code, expected)
        return [call.args[0] for call in self.execute.call_args_list]

    def test_reject_before_first_remove_if_later_space_needs_three_replicas(self):
        self.responses.update({
            "SHOW SPACES": result(["a"], ["b"]),
            "DESCRIBE SPACE a": result([1, "a", 20, number(1)]),
            "DESCRIBE SPACE b": result([2, "b", 20, number(3)]),
        })
        for _ in range(2):
            queries = self.run_script("member-leave.py", 1, STORAGED_POD_FQDNS=RETAINED)
            self.assertEqual(queries, ["SHOW SPACES", "show hosts", "DESCRIBE SPACE a",
                                       "DESCRIBE SPACE b"])
            self.api.patch_namespaced_config_map.assert_not_called()

    def test_failed_preflight_does_not_submit(self):
        for query in ("show hosts", "DESCRIBE SPACE a"):
            with self.subTest(query=query), patch.dict(self.responses, {query: result(success=False)}):
                queries = self.run_script("member-leave.py", 1, STORAGED_POD_FQDNS=RETAINED)
                self.assertIn(query, queries)
                self.assertNotIn(REMOVE, queries)
                self.api.patch_namespaced_config_map.assert_not_called()

    def test_absent_host(self):
        self.responses["show hosts"] = result(*self.hosts[1:])
        self.assertEqual(self.run_script("member-leave.py", 0), ["SHOW SPACES", "show hosts"])

    def test_reject_five_to_three_if_one_retained_host_is_offline(self):
        self.hosts.insert(-1, (HOSTS[4], 9779, "ONLINE"))
        self.responses["show hosts"] = result(*self.hosts)
        queries = self.run_script("member-leave.py", 1, STORAGED_POD_FQDNS=RETAINED)
        self.assertEqual(queries, ["SHOW SPACES", "show hosts", "DESCRIBE SPACE a"])
        self.api.create_namespaced_config_map.assert_not_called()
        self.api.patch_namespaced_config_map.assert_not_called()

    def test_reject_four_to_two_or_missing_targets_before_remove(self):
        self.hosts[3] = (HOSTS[2], 9779, "ONLINE")
        self.responses["show hosts"] = result(*self.hosts)
        two = ",".join(HOSTS[:2])
        for targets in (two, f"{two},{TARGET}", "", None):
            with self.subTest(targets=targets):
                env = {} if targets is None else {"STORAGED_POD_FQDNS": targets}
                queries = self.run_script("member-leave.py", 1, **env)
                self.assertNotIn(REMOVE, queries)
                self.api.create_namespaced_config_map.assert_not_called()
                self.api.patch_namespaced_config_map.assert_not_called()

    def test_four_to_three_submits_once_and_polls_on_retry(self):
        self.hosts[3] = (HOSTS[2], 9779, "ONLINE")
        self.responses["show hosts"] = result(*self.hosts)
        queries = self.run_script("member-leave.py", 1, STORAGED_POD_FQDNS=RETAINED)
        saved = self.api.patch_namespaced_config_map.call_args.args[2].data
        state = json.loads(json.loads(saved["member-leave"])[TARGET])
        self.assertEqual(state["a"], {"job_id": 1, "status": "RUNNING"})

        self.api.read_namespaced_config_map.return_value.data = saved
        self.responses["use a;SHOW JOB 1"] = job("FINISHED")
        queries += self.run_script("member-leave.py", 0)
        self.assertEqual(queries.count("DESCRIBE SPACE a"), 1)
        self.assertEqual(queries.count(REMOVE), 1)
        self.assertEqual(queries.count("use a;SHOW JOB 1"), 2)
        self.assertEqual(queries[-2:], [f'DROP HOSTS "{TARGET}":9779', "SUBMIT JOB BALANCE LEADER"])
        self.assertEqual(self.api.patch_namespaced_config_map.call_args.args[2].data,
                         {"member-leave": "{}"})

    def test_balance_leader_requires_all_submissions_to_succeed(self):
        self.responses["SHOW SPACES"] = result(["a"], ["b"])
        for failed in ({"a", "b"}, {"b"}, set()):
            with self.subTest(failed=failed):
                for space in ("a", "b"):
                    self.responses[f"USE {space}; SUBMIT JOB BALANCE DATA;"] = result(
                        [number(1)], success=space not in failed)
                    self.responses[f"USE {space}; SHOW JOB 1"] = job("FINISHED")
                    self.responses[f"use {space}; SUBMIT JOB BALANCE LEADER"] = result()
                queries = self.run_script("balance-data.py", int(bool(failed)))
                self.assertEqual(sum("BALANCE DATA" in q for q in queries), 2)
                self.assertEqual(sum("BALANCE LEADER" in q for q in queries), 0 if failed else 2)
