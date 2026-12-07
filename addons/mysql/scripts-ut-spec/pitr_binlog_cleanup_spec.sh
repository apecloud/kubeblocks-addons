# shellcheck shell=bash

Describe "MySQL PITR disk-pressure cleanup"
  # The DP backup container inherits the target container's component variables.
  component_member_env() {
    local rendered
    rendered=$(helm template mysql "$SHELLSPEC_CWD/addons/mysql" --show-only "templates/$1") || return 1
    ruby -ryaml -e '
      fqdns = ARGV.fetch(0)
      pod_names = fqdns.split(",").map { |host| host.split(".").first }.join(",")
      YAML.safe_load(STDIN.read, aliases: true).fetch("spec").fetch("vars").each do |var|
        ref = var.dig("valueFrom", "componentVarRef") || {}
        next if ref["compDef"] || ref["optional"]
        if ref["podFQDNs"] == "Required"
          puts "#{var.fetch("name")}=#{fqdns}"
        elsif ref["podNames"] == "Required"
          puts "#{var.fetch("name")}=#{pod_names}"
        end
      end
    ' "$2" <<< "$rendered"
  }

  setup_archive() {
    fixture=$(mktemp -d)
    prefix=mysql-0-bin
    primary_host=mysql-0.mysql-headless
    suffix_domain=mysql-headless.db.svc.cluster.test
    primary_fqdn=mysql-0.$suffix_domain
    fast_fqdn=mysql-1.$suffix_domain
    slow_fqdn=mysql-2.$suffix_domain
    component_members="$primary_fqdn,$fast_fqdn"
    printf '%s\n' 192.0.2.10 > "$fixture/dns-$primary_fqdn"
    printf '%s\n' 192.0.2.11 > "$fixture/dns-$fast_fqdn"
    printf '%s\n' 192.0.2.12 > "$fixture/dns-$slow_fqdn"
    printf '%s\n' 192.0.2.11 192.0.2.10 > "$fixture/dns-$suffix_domain"
    mkdir "$fixture/binlogs"
    local n suffix
    for ((n = 1; n <= 9; n++)); do
      printf -v suffix '%06d' "$n"
      touch "$fixture/binlogs/$prefix.$suffix"
      printf '%s.%s\t128\n' "$prefix" "$suffix" >> "$fixture/primary"
      printf 'replica-bin.%s\t128\n' "$suffix" >> "$fixture/replica"
      printf '/binlog_005/%s.%s.zst\n' "$prefix" "$suffix" >> "$fixture/objects"
    done
    printf '  Replica_IO_Running: Yes\n  Relay_Source_Log_File: %s.000009\n' "$prefix" > "$fixture/status-$fast_fqdn"
    : > "$fixture/events"
  }

  BeforeEach 'setup_archive'
  AfterEach 'rm -rf "$fixture"'

  add_slow_replica() {
    component_members="$fast_fqdn,$primary_fqdn,$slow_fqdn"
    cat "$fixture/dns-$slow_fqdn" >> "$fixture/dns-$suffix_domain"
  }

  run_archive() (
    export fixture prefix fast_fqdn slow_fqdn suffix_domain
    export DP_DB_HOST="$primary_host" DP_DB_USER='archive user[*]' DP_DB_PASSWORD=test DP_DB_PORT=3307
    export DP_TARGET_POD_NAME=mysql-0 TARGET_POD_ROLE=primary MYSQL_ADMIN_PASSWORD=''
    unset MYSQL_POD_FQDN_LIST MYSQL_PITR_POD_FQDNS
    local member_env assignment
    member_env=$(component_member_env "${component_template:-cmpd-mysql80.yaml}" "$component_members") || return 1
    while IFS= read -r assignment; do
      [[ -z $assignment ]] || export "$assignment"
    done <<< "$member_env"
    export VOLUME_DATA_DIR="$fixture" DP_BACKUP_BASE_PATH=/this-backup
    export PURGE_BINLOG=on BINLOG_ARCHIVE_INTERVAL=10 FLUSH_BINLOG_AFTER_SIZE=4096
    unset KB_ITS_MYSQL_1_HOSTNAME

    mysql() {
      local host sql columns=true
      local -a argv=("$@")
      while (( $# )); do
        case "$1" in
          -h) shift; host=$1 ;;
          -h*) host=${1#-h} ;;
          --host=*) host=${1#--host=} ;;
          -N|--skip-column-names) columns=false ;;
          --column-names) columns=true ;;
          -e) shift; sql=$1 ;;
          --execute=*) sql=${1#--execute=} ;;
        esac
        shift
      done
      printf '%s\n' "$host" >> "$fixture/mysql-hosts"
      if [[ -f "$fixture/check-argv" ]]; then
        local expected_host=$DP_DB_HOST
        local -a format=(--skip-column-names)
        case "$sql" in
          'show slave status\G'|'show replica status\G') format=() ;;
          'SHOW REPLICA STATUS\G'|'SHOW SLAVE STATUS\G') expected_host=$fast_fqdn; format=(--column-names) ;;
        esac
        if ! diff -q <(printf '%s\n' "${argv[@]}") \
            <(printf '%s\n' "--user=$DP_DB_USER" "--host=$expected_host" '--port=3307' "${format[@]}" "--execute=$sql") >/dev/null; then
          echo 'unexpected mysql argv' >> "$fixture/events"
          return 1
        fi
        printf 'argv %s\n' "$sql" >> "$fixture/events"
      fi
      case "$sql" in
        "SHOW VARIABLES LIKE 'log_bin_basename';")
          printf 'log_bin_basename\t%s/binlogs/%s\n' "$fixture" "$prefix" ;;
        'show slave status\G'|'show replica status\G') return 0 ;;
        'flush binary logs') return 0 ;;
        *'FROM information_schema.PROCESSLIST'*) printf 'unlisted.invalid:48342\n' ;;
        'SHOW REPLICAS'|'SHOW SLAVE HOSTS') printf '17\tunlisted.invalid\t3307\t1\n' ;;
        'SHOW REPLICA STATUS\G'|'SHOW SLAVE STATUS\G')
          if [[ $sql == 'SHOW REPLICA STATUS\G' && -f "$fixture/legacy-only" ]]; then return 1; fi
          [[ -s "$fixture/status-$host" ]] || return 1
          if [[ $columns == true ]]; then
            cat "$fixture/status-$host"
          else
            sed 's/^[^:]*: //' "$fixture/status-$host"
          fi
          [[ ! -f "$fixture/status-failure" ]] ;;
        'SHOW BINARY LOGS')
          if [[ $host == "$DP_DB_HOST" ]]; then
            cat "$fixture/primary"
            [[ ! -f "$fixture/inventory-failure" ]]
          else
            cat "$fixture/replica"
          fi ;;
        'PURGE BINARY LOGS TO '*)
          printf '%s %s\n' "$host" "$sql" >> "$fixture/events" ;;
        *) return 1 ;;
      esac
    }

    datasafed() {
      case "$1" in
        stat) echo 'TotalSize 0' ;;
        list)
          [[ $DATASAFED_BACKEND_BASE_PATH == "$DP_BACKUP_BASE_PATH" ]] || return 1
          case "$*" in
            'list -f --recursive / -o json') jq -Rn '[inputs | {path: .}]' < "$fixture/objects" ;;
            'list -f /binlog_005/ -o json')
              jq -Rn '[inputs | ltrimstr("/") | select(test("^binlog_005/[^/]+$")) | {path: .}]' < "$fixture/objects" ;;
            *) return 1 ;;
          esac
          if [[ -f "$fixture/malformed-json" ]]; then echo '{'; fi
          [[ ! -f "$fixture/list-failure" ]] ;;
        *) return 1 ;;
      esac
    }

    getent() {
      local name=${2%.} address
      [[ $# == 2 && $1 == ahosts && -f "$fixture/dns-$name" ]] || return 2
      while IFS= read -r address; do
        printf '%s STREAM %s\n%s DGRAM\n%s RAW\n' "$address" "$name" "$address" "$address"
      done < "$fixture/dns-$name"
      [[ ! -f "$fixture/dns-error-$name" ]]
    }
    df() { printf 'Filesystem blocks used free use mount\nvolume 100 90 10 90%% /\n'; }
    stat() { if [[ -f "$fixture/force-flush" ]]; then echo 8192; else echo 0; fi; }
    wal-g() { printf '%s\n' "$1" >> "$fixture/archive-calls"; }
    sleep() {
      [[ $1 == "$BINLOG_ARCHIVE_INTERVAL" ]] || return 1
      echo 'cycle complete' >> "$fixture/events"
      if [[ -f "$fixture/next-headless" ]]; then
        mv "$fixture/next-headless" "$fixture/dns-$suffix_domain"
        return 0
      fi
      if [[ -f "$fixture/next-slow-status" ]]; then
        mv "$fixture/next-slow-status" "$fixture/status-$slow_fqdn"
        return 0
      fi
      exit 0
    }
    export -f mysql datasafed getent df stat wal-g sleep

    # The ActionSet concatenates these scripts under bash -e.
    "$BASH" -ec 'source "$1/common-scripts.sh"; source "$1/mysql-pitr-backup.sh"' \
      _ "$SHELLSPEC_CWD/addons/mysql/dataprotection" > "$fixture/archive.log" 2>&1
    local status=$?
    if (( status != 0 )); then cat "$fixture/archive.log" >&2; fi
    cat "$fixture/events"
    return "$status"
  )

  Describe "rendered component member variables"
    Parameters
      cmpd-mysql57.yaml
      cmpd-mysql80.yaml
      cmpd-mysql84.yaml
      cmpd-mysql80-mgr.yaml
      cmpd-mysql84-mgr.yaml
      cmpd-mysql57-orc.yaml
      cmpd-mysql80-orc.yaml
    End

    It "declares the required component Pod FQDNs in $1"
      When call component_member_env "$1" "$primary_fqdn,$fast_fqdn"
      The status should be success
      The output should include "MYSQL_PITR_POD_FQDNS=$primary_fqdn,$fast_fqdn"
    End
  End

  It "stops at the first upload gap even when a newer binlog was uploaded"
    printf '/binlog_005/%s.zst\n' "$prefix.000001" "$prefix.000003" > "$fixture/objects"
    When call run_archive
    The status should be success
    The output should equal "$primary_host PURGE BINARY LOGS TO '$prefix.000002'
cycle complete"
  End

  It "keeps the first log if only similar object names or a directory match"
    printf '/binlog_005/%s\n' "$prefix.000001.zst/other.zst" "other-$prefix.000001.zst" \
      "$prefix.0000010.zst" "$prefix.000002.zst" > "$fixture/objects"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "keeps the oldest log when its only copies are outside the replay directory or nested below it"
    printf '%s\n' "/other/$prefix.000001.zst" "/binlog_005/staging/$prefix.000001.zst" \
      "/binlog_005/$prefix.000002.zst" > "$fixture/objects"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "retains the newest five primary logs and leaves the replica's own logs alone"
    When call run_archive
    The status should be success
    The output should equal "$primary_host PURGE BINARY LOGS TO '$prefix.000005'
cycle complete"
  End

  It "skips cleanup when datasafed returns objects but exits with an error"
    touch "$fixture/list-failure"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "skips cleanup when the archive listing contains invalid JSON"
    touch "$fixture/malformed-json"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "skips cleanup when SHOW BINARY LOGS returns partial output and fails"
    touch "$fixture/inventory-failure"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "skips cleanup when replica status returns a position but exits with an error"
    touch "$fixture/status-failure"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "uses the slowest applied source file in server order across a digit rollover"
    add_slow_replica
    prefix=writer.v2
    : > "$fixture/primary"
    : > "$fixture/objects"
    for suffix in 999998 999999 1000000 1000001 1000002 1000003 1000004 1000005; do
      printf '%s.%s\t128\n' "$prefix" "$suffix" >> "$fixture/primary"
      printf '/binlog_005/%s.%s.zst\n' "$prefix" "$suffix" >> "$fixture/objects"
    done
    printf 'Replica_IO_Running: Yes\nRelay_Source_Log_File: %s.1000001\n' "$prefix" > "$fixture/status-$fast_fqdn"
    printf 'Replica_IO_Running: Yes\nRelay_Source_Log_File: %s.999999\nSource_Log_File: %s.1000005\nLast_SQL_Error: reading %s.1000005\n' \
      "$prefix" "$prefix" "$prefix" > "$fixture/status-$slow_fqdn"
    When call run_archive
    The status should be success
    The output should equal "$primary_host PURGE BINARY LOGS TO '$prefix.999999'
cycle complete"
  End

  It "skips cleanup when one replica has no applied position in the primary inventory"
    add_slow_replica
    printf 'Replica_IO_Running: Yes\nRelay_Source_Log_File: retired.000001\nLast_IO_Error: reading %s.000009\n' "$prefix" > "$fixture/status-$slow_fqdn"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "purges to the slowest replica when headless DNS matches all default semisync members"
    add_slow_replica
    printf '%s\n' 2001:db8::11 >> "$fixture/dns-$fast_fqdn"
    printf '%s\n' 2001:db8::11 >> "$fixture/dns-$suffix_domain"
    printf 'Replica_IO_Running: Yes\nRelay_Source_Log_File: %s.000002\n' "$prefix" > "$fixture/status-$slow_fqdn"
    When call run_archive
    The status should be success
    The output should equal "$primary_host PURGE BINARY LOGS TO '$prefix.000002'
cycle complete"
    The contents of file "$fixture/mysql-hosts" should include "$fast_fqdn"
    The contents of file "$fixture/mysql-hosts" should include "$slow_fqdn"
    The contents of file "$fixture/mysql-hosts" should not include "$primary_fqdn"
  End

  It "never logs in to a client outside the ORC component roster"
    component_template=cmpd-mysql80-orc.yaml
    When call run_archive
    The status should be success
    The output should equal "$primary_host PURGE BINARY LOGS TO '$prefix.000005'
cycle complete"
    The contents of file "$fixture/mysql-hosts" should include "$fast_fqdn"
    The contents of file "$fixture/mysql-hosts" should not include 'unlisted.invalid'
  End

  It "skips the second purge when only the slow Pod becomes unreachable"
    add_slow_replica
    printf 'Replica_IO_Running: Yes\nRelay_Source_Log_File: %s.000002\n' "$prefix" > "$fixture/status-$slow_fqdn"
    : > "$fixture/next-slow-status"
    When call run_archive
    The status should be success
    The output should equal "$primary_host PURGE BINARY LOGS TO '$prefix.000002'
cycle complete
cycle complete"
  End

  It "skips the second purge when the slow replica loses its source connection but still answers SQL"
    add_slow_replica
    printf 'Replica_IO_Running: Yes\nRelay_Source_Log_File: %s.000002\n' "$prefix" > "$fixture/status-$slow_fqdn"
    sed 's/IO_Running: Yes/IO_Running: Connecting/' "$fixture/status-$slow_fqdn" > "$fixture/next-slow-status"
    When call run_archive
    The status should be success
    The output should equal "$primary_host PURGE BINARY LOGS TO '$prefix.000002'
cycle complete
cycle complete"
    The contents of file "$fixture/archive-calls" should equal "binlog-push
binlog-push"
  End

  It "skips the second purge when headless DNS gains a Connecting replica outside the startup roster"
    cat "$fixture/dns-$suffix_domain" "$fixture/dns-$slow_fqdn" > "$fixture/next-headless"
    printf 'Replica_IO_Running: Connecting\nRelay_Source_Log_File: %s.000002\n' "$prefix" > "$fixture/status-$slow_fqdn"
    When call run_archive
    The status should be success
    The output should equal "$primary_host PURGE BINARY LOGS TO '$prefix.000005'
cycle complete
cycle complete"
    The contents of file "$fixture/archive-calls" should equal "binlog-push
binlog-push"
    The contents of file "$fixture/mysql-hosts" should not include "$slow_fqdn"
    The contents of file "$fixture/mysql-hosts" should not include '192.0.2.12'
  End

  It "skips the purge when DNS returns a different member with the same address count"
    cat "$fixture/dns-$primary_fqdn" "$fixture/dns-$slow_fqdn" > "$fixture/dns-$suffix_domain"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  Describe "incomplete DNS answers"
    Parameters
      headless error
      headless empty
      pod error
      pod empty
    End

    It "continues archiving without purging on a $1 lookup with an $2 result"
      name=$suffix_domain
      if [[ $1 == pod ]]; then name=$fast_fqdn; fi
      if [[ $2 == error ]]; then touch "$fixture/dns-error-$name"; else : > "$fixture/dns-$name"; fi
      When call run_archive
      The status should be success
      The output should equal 'cycle complete'
      The contents of file "$fixture/archive-calls" should equal 'binlog-push'
    End
  End

  It "continues archiving without a purge when the target primary is missing from the roster"
    component_members="$fast_fqdn"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "continues archiving without a purge when the primary is the only member"
    component_members="$primary_fqdn"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "continues archiving when the expected component roster is unavailable"
    component_members=''
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "passes literal connection arguments through the 5.7 fallbacks, flush and purge"
    primary_host='primary host[*]'
    touch "$fixture/check-argv" "$fixture/legacy-only" "$fixture/force-flush"
    printf '  Slave_IO_Running: Yes\n  Relay_Master_Log_File: %s.000009\n' "$prefix" > "$fixture/status-$fast_fqdn"
    When call run_archive
    The status should be success
    The output should include "argv SHOW VARIABLES LIKE 'log_bin_basename';"
    The output should include 'argv show slave status\G'
    The output should include 'argv flush binary logs'
    The output should include 'argv SHOW REPLICA STATUS\G'
    The output should include 'argv SHOW SLAVE STATUS\G'
    The output should include 'argv SHOW BINARY LOGS'
    The output should include "$primary_host PURGE BINARY LOGS TO '$prefix.000005'"
    The output should not include 'unexpected mysql argv'
    The output should include 'cycle complete'
  End
End
