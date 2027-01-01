"""Regression tests for issue #3564; run with python3 -m unittest discover -s addons/mysql/tests."""
import json
import os
from pathlib import Path
import subprocess
import shutil
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[1] / 'scripts'
SWITCHED_TOPOLOGY = '''[
  {"Key":{"Hostname":"mysql-0"},"MasterKey":{"Hostname":"mysql-1"},
   "ReadOnly":true,"ReplicationIOThreadRuning":true,"ReplicationSQLThreadRuning":true,
   "IsLastCheckValid":true,"IsRecentlyChecked":true},
  {"Key":{"Hostname":"mysql-1"},"MasterKey":{"Hostname":""},
   "ReadOnly":false,"IsCoMaster":false,"IsLastCheckValid":true,"IsRecentlyChecked":true}
]'''


class AliasTests(unittest.TestCase):
    def run_shell(self, script, body, mock, **env):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            client = root / 'client'
            client.write_text('#!/bin/bash\n' + mock)
            client.chmod(0o755)
            source = (SCRIPTS / script).read_text()
            source = source.replace('/scripts/orchestrator-client', str(client))
            source = source.replace('/kubeblocks/orchestrator-client', str(client))
            source = source.replace('/orc-scripts/orchestrator-client', str(client))
            path = root / 'script'
            path.write_text(source)
            mock_sleep = 'sleep() { SECONDS=$((SECONDS + ${1%%.*})); }'
            return subprocess.run(['bash', '-c', mock_sleep + '; source "$1"; ' + body,
                                   'test', str(path)], text=True, capture_output=True,
                                  env={**os.environ, 'TEST_STATE': str(root / 'discovered'), 'CLUSTER_NAME': 'business',
                                       'TEST_TOPOLOGY': SWITCHED_TOPOLOGY,
                                       'POD_NAME': 'mysql-2', 'MYSQL_POD_FQDN_LIST': 'mysql-0,mysql-1,mysql-2',
                                       **env})

    def test_alias_lookup_does_not_repair_healthy_alias(self):
        result = self.run_shell('init-mysql-instance-for-orc.sh', 'find_cluster_master', '''
case "$*" in
  '-c api -path clusters-info') echo '[{"ClusterAlias":"business","ClusterName":"mysql-1:3306"}]';;
  '-c which-cluster-master -i mysql-1:3306') echo mysql-1:3306;;
  *) exit 99;;
esac
''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), 'mysql-1:3306')

    def test_missing_alias_uses_peer_and_repairs_without_reset(self):
        result = self.run_shell('init-mysql-instance-for-orc.sh', '''
mysql() { echo 'UNEXPECTED SQL' >&2; exit 99; }
find_cluster_master
''', '''
case "$*" in
  '-c api -path clusters-info') echo '[]';;
  '-c api -path search?s=mysql-0') echo '[{"Key":{"Hostname":"mysql-0"},"ClusterName":"mysql-0:3306"}]';;
  '-c which-cluster-master -i mysql-0:3306') echo mysql-1:3306;;
  '-c set-cluster-alias -i mysql-1:3306 -alias business') echo REPAIRED;;
  *) exit 99;;
esac
''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), 'mysql-1:3306')
        self.assertIn('REPAIRED', result.stderr)
        self.assertNotIn('UNEXPECTED SQL', result.stderr)

    def test_missing_peer_and_null_alias_are_not_primary(self):
        result = self.run_shell('init-mysql-instance-for-orc.sh', 'find_cluster_master', '''
if [[ "$*" == '-c api -path clusters-info' ]]; then echo null; else exit 1; fi
''')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, '')

    def test_peer_lookup_survives_alias_repair_failure(self):
        result = self.run_shell('init-mysql-instance-for-orc.sh', 'find_cluster_master', '''
case "$*" in
  '-c api -path clusters-info'|'-c api -path search?s=mysql-0') echo '[]';;
  '-c api -path search?s=mysql-1') echo '[{"Key":{"Hostname":"mysql-1"},"ClusterName":"mysql-1:3306"}]';;
  '-c which-cluster-master -i mysql-1:3306') echo mysql-1:3306;;
  '-c set-cluster-alias -i mysql-1:3306 -alias business') exit 1;;
  *) exit 1;;
esac
''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), 'mysql-1:3306')

    def test_switchover_persists_alias_after_takeover(self):
        result = self.run_shell('orc-switchover.sh', '', '''
case "$*" in
  '-c which-cluster-master -i mysql-0') echo mysql-0:3306;;
  '-c graceful-master-takeover-auto -i mysql-0 -d mysql-1') echo TAKEN_OVER;;
  '-c api -path cluster/instance/mysql-0/3306') echo "$TEST_TOPOLOGY";;
  '-c set-cluster-alias -i mysql-0 -alias business') echo REPAIRED;;
  *) exit 99;;
esac
''', KB_SWITCHOVER_ROLE='primary', KB_SWITCHOVER_CURRENT_NAME='mysql-0',
            KB_SWITCHOVER_CANDIDATE_NAME='mysql-1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('REPAIRED', result.stdout)

    def test_switchover_retry_repairs_alias_without_another_takeover(self):
        result = self.run_shell('orc-switchover.sh', '', """
case "$*" in
  '-c which-cluster-master -i mysql-0') echo mysql-1:3306;;
  '-c api -path cluster/instance/mysql-0/3306') echo "$TEST_TOPOLOGY";;
  '-c set-cluster-alias -i mysql-0 -alias business') echo REPAIRED;;
  *) exit 99;;
esac
""", KB_SWITCHOVER_ROLE='primary', KB_SWITCHOVER_CURRENT_NAME='mysql-0')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('REPAIRED', result.stdout)

    def test_switchover_reports_failed_alias_persistence(self):
        result = self.run_shell('orc-switchover.sh', '', """
case "$*" in
  '-c which-cluster-master -i mysql-0') echo mysql-1:3306;;
  '-c api -path cluster/instance/mysql-0/3306') echo "$TEST_TOPOLOGY";;
  *) exit 1;;
esac
""", KB_SWITCHOVER_ROLE='primary', KB_SWITCHOVER_CURRENT_NAME='mysql-0')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('failed to persist the cluster alias', result.stderr)

    def test_bootstrap_rediscovers_forgotten_replica(self):
        result = self.run_shell('init-mysql-instance-for-orc.sh', """
mysql_note() { :; }
create_mysql_user() { :; }
change_master() { :; }
setup_master_slave
""", """
case "$*" in
  '-c api -path clusters-info') echo '[{"ClusterAlias":"business","ClusterName":"mysql-1:3306"}]';;
  '-c which-cluster-master -i mysql-1:3306') echo mysql-1:3306;;
  '-c which-cluster -i mysql-2') [[ -f "$TEST_STATE" ]] && echo mysql-1:3306;;
  '-c discover -i mysql-2') touch "$TEST_STATE";;
  *) exit 99;;
esac
""")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_client_persists_current_cluster_identity(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'gsed').symlink_to(shutil.which('sed'))
            curl = root / 'curl'
            curl.write_text("#!/bin/bash\n" + r"""
[[ "$*" == *--head* ]] && exit 0
case "${!#}" in
  */cluster-info/mysql-0) echo '{"ClusterName":"mysql-1:3306"}';;
  */set-cluster-alias/mysql-1%3A3306?alias=business%20name) echo '{"Code":"OK"}';;
  *) echo '{"Code":"ERROR","Message":"unexpected URL"}';;
esac
printf '\n200'
""")
            curl.chmod(0o755)
            result = subprocess.run(['bash', str(SCRIPTS / 'orchestrator-client.sh'),
                                     '-c', 'set-cluster-alias', '-i', 'mysql-0',
                                     '-alias', 'business name'], text=True, capture_output=True,
                                    env={**os.environ, 'PATH': str(root) + ':' + os.environ['PATH'],
                                         'ORCHESTRATOR_API': 'http://test/api'})
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout)['Code'], 'OK')


if __name__ == '__main__':
    unittest.main()
