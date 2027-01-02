# shellcheck shell=bash

Describe "ProxySQL writer readiness"
  check_probe() (
    source ../scripts/writer-ready.sh
    MYSQL_FQDNS=mysql-0.headless,mysql-1.headless
    BACKEND_TLS_ENABLED=false
    PROXYSQL_MONITOR_PASSWORD=fixture
    writer() { echo "$candidate"; }
    mysql() { echo "$backend"; }

    candidate=mysql-0.headless
    backend=mysql-0
    check_writer || return 1
    for candidate in "" foreign.headless mysql-1.headless $'mysql-0.headless\nmysql-1.headless'; do
      if check_writer; then return 1; fi
    done
    candidate=non-mgr
    check_writer || return 1
    candidate=mysql-0.headless
    backend=""
    if check_writer; then return 1; fi
    mysql() { return 1; }
    if check_writer; then return 1; fi
    return 0
  )

  It "rejects missing, ambiguous, unknown and unverified writers"
    When call check_probe
    The status should be success
  End
End
