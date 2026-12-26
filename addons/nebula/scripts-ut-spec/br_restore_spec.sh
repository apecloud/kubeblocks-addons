# shellcheck shell=bash

Describe "NebulaGraph BR restore"
  setup_restore() {
    tools=$(mktemp -d)
    export tools IS_STORAGED=true NEBULA_METAD_SVC=m1:9559,m2:9559
    export GRAPHD_POD_FQDNS=g1:9669 STORAGED_POD_FQDNS=s1,s2:9779
    export DATASAFED_CONF="$tools/conf" DP_TERMINATION_LOG="$tools/termination"
    export DP_BACKUP_BASE_PATH=/demo/backup DP_DATASAFED_BIN_PATH="$tools"
    export NEBULA_BR_TOPOLOGY_RETRIES=2
    touch "$DP_TERMINATION_LOG" "$tools/events"
    cat ../dataprotection/br-common.sh ../dataprotection/br-restore.sh > "$tools/restore"
    cat > "$DATASAFED_CONF" <<'CONF'
root = bucket
access_key_id = test-id
secret_access_key = test-secret
region =
CONF
    cat > "$tools/timeout" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$tools/probes"
host=${4%/8999}
host=${host##*/}
case ",$unreachable," in *",$host,"*) exit 124 ;; esac
if [ "$host" = "$late" ] && [ ! -e "$tools/late" ]; then
  touch "$tools/late"
  exit 1
fi
STUB
    cat > "$tools/datasafed" <<'STUB'
#!/bin/sh
[ "$*" = "list -d /" ] && [ "$DATASAFED_BACKEND_BASE_PATH" = "/demo/backup" ] || exit 1
if [ -z "$empty_backup" ]; then printf '%s\n' /backup/2/ /backup/10/; fi
STUB
    cat > "$tools/br" <<'STUB'
#!/bin/sh
echo br >> "$tools/events"
printf '%s\n' "$@" > "$tools/args"
if [ "$(grep -c '^br$' "$tools/events")" -le "${topology_errors:-0}" ]; then
  echo "physical topology mismatch" >&2
  exit 1
fi
if [ -n "$br_error" ]; then echo "restore failed" >&2; exit 2; fi
if [ -n "$diagnostic" ]; then echo "S3 diagnostic: test-id test-secret" >&2; fi
echo "restore complete"
STUB
    cat > "$tools/curl" <<'STUB'
#!/bin/sh
printf 'curl %s\n' "$*" >> "$tools/events"
case "$signal_error" in
  transient) if [ ! -e "$tools/retried" ]; then touch "$tools/retried"; exit 7; fi ;;
  persistent) echo "still pending"; exit 0 ;;
esac
echo "signal file deleted successfully"
STUB
    cat > "$tools/sleep" <<'STUB'
#!/bin/sh
printf 'sleep %s\n' "$1" >> "$tools/events"
STUB
    chmod +x "$tools/"{br,curl,datasafed,sleep,timeout}
  }

  cleanup_restore() {
    rm -rf "$tools"
  }

  run_restore() {
    PATH="$tools:$PATH" "$SHELLSPEC_SHELL" "$tools/restore"
  }

  Before "setup_restore"
  After "cleanup_restore"

  Context "on a non-storaged component"
    It "reports a missing metad agent in both logs without restoring"
      export IS_STORAGED=false unreachable=m2 NEBULA_BR_GUARD_TIMEOUT=0
      msg='NebulaGraph BR restore needs ALL components in restore mode, but metad m2 is not. On KubeBlocks >=1.2 set restore parameter dataprotection.kubeblocks.io/source-target-name=<any>; on KubeBlocks 1.0/1.1 annotate graphd, metad and storaged in kubeblocks.io/restore-from-backup.'
      When call run_restore
      The status should eq 1
      The output should eq "$msg"
      The contents of file "$DP_TERMINATION_LOG" should eq "$msg"
      The contents of file "$tools/events" should eq ""
    End

    It "does not create a missing termination log"
      unset IS_STORAGED
      export unreachable=m1 NEBULA_BR_GUARD_TIMEOUT=0 DP_TERMINATION_LOG="$tools/missing"
      When call run_restore
      The status should eq 1
      The output should include "source-target-name"
      The file "$DP_TERMINATION_LOG" should not be exist
    End

    It "rejects an empty metad list"
      unset IS_STORAGED NEBULA_METAD_SVC
      When call run_restore
      The status should eq 1
      The stderr should include "NEBULA_METAD_SVC"
      The contents of file "$tools/events" should eq ""
    End

    It "requires every metad TCP probe to succeed and leaves BR to storaged"
      unset IS_STORAGED
      When call run_restore
      The status should be success
      The output should include "storaged"
      The contents of file "$tools/probes" should eq $'3 bash -c </dev/tcp/m1/8999\n3 bash -c </dev/tcp/m2/8999'
      The contents of file "$tools/events" should eq ""
    End
  End

  Context "with missing hosts"
    Parameters
      NEBULA_METAD_SVC
      GRAPHD_POD_FQDNS
      STORAGED_POD_FQDNS
    End
    It "rejects a blank list before preflight"
      printf -v "$1" '%s' '  ,  '
      When call run_restore
      The status should eq 1
      The stderr should include "$1"
      The file "$tools/probes" should not be exist
      The contents of file "$tools/events" should eq ""
    End
  End

  It "lists every unreachable agent at the preflight deadline"
    export unreachable=g1,s2 NEBULA_BR_PREFLIGHT_TIMEOUT=0
    When call run_restore
    The status should eq 1
    The stderr should include "g1"
    The stderr should include "s2"
    The contents of file "$tools/events" should eq ""
  End

  It "checks all hosts, passes separate arguments and deletes signals in order"
    echo "endpoint = http://minio:9000" >> "$DATASAFED_CONF"
    When call run_restore
    The status should be success
    The output should eq "restore complete"
    The contents of file "$tools/args" should eq $'restore\nfull\n--meta\nm1:9559\n--storage\ns3://bucket/demo/backup\n--name\n10\n--s3.access_key\ntest-id\n--s3.secret_key\ntest-secret\n--s3.endpoint\nhttp://minio:9000'
    The contents of file "$tools/probes" should eq $'3 bash -c </dev/tcp/m1/8999\n3 bash -c </dev/tcp/m2/8999\n3 bash -c </dev/tcp/g1/8999\n3 bash -c </dev/tcp/s1/8999\n3 bash -c </dev/tcp/s2/8999'
    The contents of file "$tools/events" should eq "br
sleep 10
curl -fsS --max-time 10 http://m1:8999/deleteSignal
curl -fsS --max-time 10 http://m2:8999/deleteSignal
sleep 5
curl -fsS --max-time 10 http://g1:8999/deleteSignal
curl -fsS --max-time 10 http://s1:8999/deleteSignal
curl -fsS --max-time 10 http://s2:8999/deleteSignal"
  End

  It "retries a late agent and omits an empty endpoint"
    export late=g1
    echo "endpoint =" >> "$DATASAFED_CONF"
    When call run_restore
    The status should be success
    The output should include "restore complete"
    The contents of file "$tools/args" should not include "--s3.endpoint"
    The contents of file "$tools/events" should start with $'sleep 3\nbr'
  End

  It "redacts S3 credentials even if BR includes them in diagnostics"
    export diagnostic=true
    When call run_restore
    The status should be success
    The output should include "S3 diagnostic"
    The output should not include "test-id"
    The output should not include "test-secret"
  End

  Context "S3 endpoint host and path"
    Parameters
      Minio false http://minio http://minio:80
      MINIO false http://minio/ http://minio:80/
      miNIo false https://minio/path/ https://minio:443/path/
      Minio false https://minio:9000/path https://minio:9000/path
      Minio false 'http://[fd00::1]/' 'http://[fd00::1]:80/'
      Other true https://store https://store:443
      AWS false https://store https://store
    End
    It "adds a default port only for path-style hosts without a port"
      printf 'provider = %s\nforce_path_style = %s\nendpoint = %s\n' "$1" "$2" "$3" >> "$DATASAFED_CONF"
      When call run_restore
      The status should be success
      The output should include "restore complete"
      The contents of file "$tools/args" should end with $'--s3.endpoint\n'"$4"
    End
  End

  It "retries topology errors on stderr up to the last allowed attempt"
    export topology_errors=2
    When call run_restore
    The status should be success
    The output should include "restore complete"
    The contents of file "$tools/events" should start with $'br\nsleep 15\nbr\nsleep 15\nbr\nsleep 10'
  End

  It "stops at the topology retry limit without deleting signals"
    export topology_errors=3
    When call run_restore
    The status should eq 1
    The output should include "physical topology"
    The contents of file "$tools/events" should eq $'br\nsleep 15\nbr\nsleep 15\nbr'
  End

  Context "a non-topology error"
    Parameters
      0 br
      1 $'br\nsleep 15\nbr'
    End
    It "fails immediately even when a previous attempt had a topology error"
      export topology_errors="$1" br_error=true
      When call run_restore
      The status should eq 1
      The output should include "restore failed"
      The contents of file "$tools/events" should eq "$2"
    End
  End

  It "retries a failed deleteSignal request on the same host"
    export signal_error=transient
    When call run_restore
    The status should be success
    The output should include "restore complete"
    The contents of file "$tools/events" should include $'m1:8999/deleteSignal\nsleep 3\ncurl -fsS --max-time 10 http://m1:8999/deleteSignal'
  End

  It "fails on an unexpected reply at the host deadline"
    export signal_error=persistent NEBULA_BR_SIGNAL_TIMEOUT=0
    When call run_restore
    The status should eq 1
    The output should include "restore complete"
    The stderr should include "m1"
    The contents of file "$tools/events" should end with "m1:8999/deleteSignal"
  End

  It "rejects an empty backup directory before running BR"
    export empty_backup=true
    When call run_restore
    The status should eq 1
    The stderr should eq "No backup directory found"
    The contents of file "$tools/events" should eq ""
  End
End
