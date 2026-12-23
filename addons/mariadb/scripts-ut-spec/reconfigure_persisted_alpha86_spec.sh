# shellcheck shell=sh

Describe "MariaDB Reconfigure"
  ADDON_ROOT="${SHELLSPEC_CWD:?}/addons/mariadb"
  CMPD_ENTRYPOINT="${ADDON_ROOT}/scripts/replication-entrypoint.sh"
  SEMISYNC_CFG="${ADDON_ROOT}/config/mariadb-semisync.tpl"
  EFFECT_SCOPE="${ADDON_ROOT}/config/mariadb-config-effect-scope.yaml"
  CHART="${ADDON_ROOT}/Chart.yaml"

  rendered="${SHELLSPEC_TMPBASE:?}/mariadb-actions"
  # Read the mode from the same reconfigure.exec block KBAgent uses.
  extract_action() {
    : > "$rendered/$2.env"
    awk -v source="mariadb/templates/$1.yaml" -v env_file="$rendered/$2.env" '
      /^# Source:/ { selected = ($3 == source) }
      selected && /^      reconfigure:$/ { action = 1 }
      action && /^        exec:$/ { in_exec = 1 }
      in_exec && /^          env:$/ { in_env = 1; next }
      in_env && /^          [^ ]/ { in_env = 0 }
      in_env && /^            - name: MARIADB_REPLICATION_MODE$/ { key = $3; next }
      in_env && key && /^              value: / {
        gsub(/"/, "", $2)
        print key "=" $2 > env_file
        key = ""
      }
      in_exec && /^            - \|$/ { body = 1; next }
      body && /^            - reconfigure$/ { found = 1; exit }
      body { print substr($0, 15) }
      END { if (!found) exit 1 }
    ' "$rendered/manifest" > "$rendered/$2" || return 1
    # Rebase only the script volume so the action sources the real mapper.
    sed 's|/scripts/|$ACTION_DIR/scripts/|g' "$rendered/$2" > "$rendered/$2.sh"
  }

  render_actions() {
    mkdir -p "$rendered"
    for mode in "" async semisync; do
      helm template mariadb "$ADDON_ROOT" --set-string dataMountPath="$rendered/custom" \
        --set-string "replication.mode=$mode" > "$rendered/manifest" || return 1
      extract_action cmpd-replication "cmpd-replication${mode:+-$mode}" || return 1
    done
    for topology in cmpd cmpd-galera; do
      extract_action "$topology" "$topology" || return 1
    done
  }
  BeforeAll render_actions

  Describe "ComponentDefinition names"
    rendered_cmpd_names() {
      helm template mariadb "$1" | awk '
        /^---$/ { cmpd = 0 }
        /^kind: ComponentDefinition$/ { cmpd = 1 }
        cmpd && /^  name:/ { print $2; cmpd = 0 }
      ' | LC_ALL=C sort
    }

    Parameters
      "current"
      "repackaged"
    End

    It "uses the $1 chart version for all three topologies"
      chart="${ADDON_ROOT}"
      version=$(awk '/^version:[[:space:]]/ { print $2; exit }' "${CHART}")
      if [ "$1" = "repackaged" ]; then
        version="${version}-test"
        helm package "${chart}" --version "${version}" --destination "${SHELLSPEC_TMPBASE}" >/dev/null
        chart="${SHELLSPEC_TMPBASE}/mariadb-${version}.tgz"
      fi

      When call rendered_cmpd_names "${chart}"
      The status should be success
      The output should equal "mariadb-${version}
mariadb-galera-${version}
mariadb-replication-merged-${version}"
    End
  End

  extract_start_mariadbd_function_body() {
    awk '
      /^[[:space:]]*start_mariadbd_process\(\) \{/ { in_func = 1; print; next }
      in_func && /^[[:space:]]*\}[[:space:]]*$/ { print; exit }
      in_func { print }
    ' "${CMPD_ENTRYPOINT}"
  }

  Describe "Guard 2: --defaults-extra-file is the FIRST mariadbd option"
    It "start_mariadbd_process function body includes the --defaults-extra-file flag"
      When call extract_start_mariadbd_function_body
      The status should be success
      The output should include '--defaults-extra-file=${DATA_DIR}/runtime-overrides.cnf'
    End

    It "the --defaults-extra-file flag appears immediately after the mariadbd command (positional first arg)"
      # MariaDB requires --defaults-* flags to be the first option.
      # We assert by source-order: the line containing
      # `docker-entrypoint.sh mariadbd \` must be IMMEDIATELY followed
      # by the `--defaults-extra-file=...` line (allowing only
      # whitespace and line-continuation markers).
      When run sh -c '
        awk "
          /docker-entrypoint\.sh mariadbd \\\\/ { found_mariadbd = NR; next }
          found_mariadbd && NR == found_mariadbd + 1 {
            if (\$0 ~ /--defaults-extra-file=/) {
              print \"OK\"
            } else {
              print \"FAIL: line after mariadbd is not --defaults-extra-file: \" \$0
            }
            exit
          }
        " "'${CMPD_ENTRYPOINT}'"
      '
      The status should be success
      The output should equal "OK"
    End

    It "the --defaults-extra-file flag precedes --server-id in source order"
      When run sh -c '
        defaults_line=$(grep -n "defaults-extra-file=" "'${CMPD_ENTRYPOINT}'" | head -1 | cut -d: -f1)
        server_id_line=$(grep -n -- "--server-id=" "'${CMPD_ENTRYPOINT}'" | head -1 | cut -d: -f1)
        if [ -n "${defaults_line}" ] && [ -n "${server_id_line}" ] && [ "${defaults_line}" -lt "${server_id_line}" ]; then
          echo "OK"
        else
          echo "FAIL: defaults-extra-file at line ${defaults_line:-none}, server-id at line ${server_id_line:-none}"
        fi
      '
      The status should be success
      The output should equal "OK"
    End
  End

  It "starts all three actions with stderr isolation and keeps persistence local to replication"
    check_action_scope() {
      for topology in cmpd cmpd-galera cmpd-replication; do
        [ "$(head -1 "$rendered/$topology")" = 'exec 3>&2 2>/dev/null' ] || return 1
        ! grep -Eq 'fill_config_parameters_or_defer|skipped_count|emit_config_parameters|--print-defaults' \
          "$rendered/$topology" || return 1
      done
      ! grep -Eq 'runtime-overrides|replication-mode-mapper' "$rendered/cmpd" "$rendered/cmpd-galera" || return 1
      grep -q 'runtime-overrides.d' "$rendered/cmpd-replication"
    }
    When call check_action_scope
    The status should be success
  End

  Describe "ParametersDefinitions"
    Parameters
      mariadb-standalone-pd
      mariadb-replication-pd
      mariadb-galera-pd
    End
    It "renders explicit restart policy and unchanged ordered lists for $1"
      check_pd() {
        awk '/^(dynamic|static|immutable)Parameters:/ { print $1 }
             /^  - / { print $2 }' "$EFFECT_SCOPE" > "$rendered/expected"
        awk -v name="$1" '
          /^---$/ { selected = array = 0 }
          /^  name:/ && $2 == name { selected = 1 }
          selected && /^  reloadStaticParamsBeforeRestart: false$/ { reload++ }
          selected && /^  mergeReloadAndRestart: true$/ { merge++ }
          selected && /^  [a-z]/ { array = ($1 ~ /^(dynamic|static|immutable)Parameters:$/); if (array) print $1 }
          selected && array && /^    - / { print $2 }
          END { if (reload != 1 || merge != 1) exit 1 }
        ' "$rendered/manifest" > "$rendered/actual" || return 1
        diff -u "$rendered/expected" "$rendered/actual"
      }
      When call check_pd "$1"
      The status should be success
    End
  End

  It "keeps the ConfigMap directory available for live projection"
    check_projection() {
      awk '
      /^# Source:/ { selected = ($3 == "mariadb/templates/cmpd-replication.yaml") }
      !selected { next }
      /mountPath: \/etc\/mysql\/conf.d$/ { mount = 1; next }
      mount && /name: mariadb-config$/ { found = 1 }
      mount && /^ *- / { mount = 0 }
      mount && /subPath:/ { bad = 1 }
      END { exit (!found || bad) }
      ' "$rendered/manifest"
    }
    When call check_projection
    The status should be success
  End

  Describe "override loader"
    Parameters
      init
      entrypoint
    End
    It "creates both directories with group access and ordered includes in $1"
      run_loader() {
        export DATA_DIR="$rendered/custom"
        mkdir -p "$DATA_DIR"
        if [ "$1" = init ]; then
          sed -n '/cp -r \/bin\/syncer /,/rm -f .*\.replication-ready/p' "$rendered/manifest" |
            sed '1d;$d' > "$rendered/loader.sh"
        else
          awk '/^chown -R mysql:mysql/ { owned=1 }
               owned && /^# Re-apply/ { loader=1 }
               /^if \[ -r \/scripts\/seed-/ { exit }
               loader {print}' "$CMPD_ENTRYPOINT" > "$rendered/loader.sh"
        fi
        # No privileged ownership changes in the test environment.
        printf 'chgrp() { printf "%%s\\n" "$*" >> "%s/groups"; }\nchown() { chgrp "$@"; }\n' \
          "$rendered" > "$rendered/group.sh"
        : > "$rendered/groups"
        bash -ec '. "$1/group.sh"; . "$1/loader.sh"' loader "$rendered" || return 1
        for name in mode-overrides.d runtime-overrides.d runtime-overrides.cnf; do
          group=1000
          [ "$1" = init ] || group=mysql:1000
          grep -Fxq "$group $DATA_DIR/$name" "$rendered/groups" || return 1
          perm=0770
          [ "$name" != runtime-overrides.cnf ] || perm=0660
          [ -n "$(find "$DATA_DIR/$name" -prune -perm "$perm")" ] || return 1
        done
        printf '!includedir %s/mode-overrides.d/\n!includedir %s/runtime-overrides.d/\n' \
          "$DATA_DIR" "$DATA_DIR" | cmp - "$DATA_DIR/runtime-overrides.cnf"
      }
      When call run_loader "$1"
      The status should be success
    End
  End

  Describe "rendered single-key action"
    setup_action() {
      ACTION_DIR=$(mktemp -d "$rendered/case.XXXXXX")
      export ACTION_DIR
      export MARIADB_DATADIR="$ACTION_DIR/mysql"
      unset MARIADB_REPLICATION_MODE exec_env
      export SYNCERCTL_BIN="$ACTION_DIR/bin/syncerctl"
      export MARIADB_ROOT_PASSWORD=MockCredential SQL_LOG="$ACTION_DIR/sql"
      export TMPDIR="$ACTION_DIR"
      user_dir="$MARIADB_DATADIR/runtime-overrides.d"
      switch=rpl_semi_sync_master_enabled
      action=cmpd-replication
      action_shell=/bin/sh
      action_path="$ACTION_DIR/bin:$PATH"
      mkdir -p "$ACTION_DIR/bin" "$ACTION_DIR/scripts" "$user_dir"
      cp "$ADDON_ROOT/scripts/replication-mode-mapper.sh" "$ACTION_DIR/scripts/"
      : > "$SQL_LOG"
      cat > "$ACTION_DIR/bin/mariadb" <<'CLIENT'
#!/bin/sh
for sql do :; done
printf '%s\n' "$sql" >> "$SQL_LOG"
printf 'RawClientOutput\n' >&2
case "$sql" in
  *@@global.read_only*) printf '%s\n' "$MOCK_RO" ;;
  *'SHOW SLAVE STATUS'*)
    printf '  Slave_IO_Running: %s\n  Slave_SQL_Running: %s\n  Last_IO_Errno: %s\n  Last_SQL_Errno: %s\n' \
      "${MOCK_IO:-Yes}" "${MOCK_SQL:-Yes}" "${MOCK_IO_ERR:-0}" "${MOCK_SQL_ERR:-0}" ;;
  *@@global.rpl_semi_sync_master_enabled*) printf '%s\n' "$MOCK_MASTER" ;;
  *@@global.rpl_semi_sync_slave_enabled*) printf '%s\n' "$MOCK_SLAVE" ;;
  'SET GLOBAL '*)
    if [ -n "${MOCK_ERROR:-}" ]; then
      printf '%s\n' "$MOCK_ERROR" >&2
      exit "${MOCK_RC:-1}"
    fi ;;
  *) exit 1 ;;
esac
CLIENT
      printf '#!/bin/sh\nprintf "%%s\\n" "$MOCK_ROLE"\n' > "$SYNCERCTL_BIN"
      chmod +x "$ACTION_DIR/bin/"*
    }

    cleanup_action() {
      chmod 0700 "$user_dir" 2>/dev/null || true
      rm -rf "$ACTION_DIR"
    }

    run_action() {
      rc=0
      body=$(cat "$rendered/$action.sh")
      while IFS= read -r assignment; do
        export "$assignment"
      done < "${exec_env:-$rendered/$action.env}"
      PATH="$action_path" "$action_shell" -c "$body" reconfigure "$@" 2>"$ACTION_DIR/diag" || rc=$?
      if [ "$rc" -eq 0 ]; then
        [ ! -s "$ACTION_DIR/diag" ] || return 98
      else
        [ "$(wc -l < "$ACTION_DIR/diag")" -eq 1 ] &&
          [ "$(wc -c < "$ACTION_DIR/diag")" -le 150 ] || return 97
        cat "$ACTION_DIR/diag" >&2
      fi
      return "$rc"
    }
    BeforeEach setup_action
    AfterEach cleanup_action

    It "declares the configured mode only in the replication reconfigure exec environment"
      When call run_action "$switch"
      The status should equal 0
      The contents of file "$SQL_LOG" should equal 'SET GLOBAL `rpl_semi_sync_master_enabled` = DEFAULT;'
      The contents of file "$rendered/cmpd-replication.env" should equal "MARIADB_REPLICATION_MODE="
      The contents of file "$rendered/cmpd-replication-async.env" should equal "MARIADB_REPLICATION_MODE=async"
      The contents of file "$rendered/cmpd-replication-semisync.env" should equal "MARIADB_REPLICATION_MODE=semisync"
      The contents of file "$rendered/cmpd.env" should equal ""
      The contents of file "$rendered/cmpd-galera.env" should equal ""
    End

    Describe "argv and safe diagnostics"
      Parameters
        cmpd
        cmpd-galera
        cmpd-replication
      End
      It "rejects missing arguments on $1 even with dynamic environment keys"
        action=$1
        export long_query_time=7
        When call run_action
        The status should equal 112
        The stderr should equal "expected 1 or 2 arguments"
        The contents of file "$SQL_LOG" should equal ""
      End
      It "rejects extra arguments without a key prefix on $1"
        action=$1
        When call run_action sql_mode SecretToken2026 extra
        The status should equal 112
        The stderr should equal "expected 1 or 2 arguments"
        The contents of file "$SQL_LOG" should equal ""
      End
      It "does not expose unknown tokens on $1"
        action=$1
        When call run_action SecretToken2026
        The status should equal 112
        The stderr should equal "unsupported or invalid dynamic parameter"
        The contents of file "$SQL_LOG" should equal ""
      End
      It "uses the canonical key for an engine rejection on $1"
        action=$1
        export MOCK_ERROR="ERROR 1231 (42000): SecretToken2026 MockCredential"
        When call run_action sql-mode SecretToken2026
        The status should equal 112
        The stderr should equal "sql_mode: engine rejected assignment (ERROR 1231)"
        The stdout should be blank
        The path "$user_dir/sql_mode.cnf" should not be exist
      End
      It "distinguishes an empty value from a reset on $1"
        action=$1
        When call run_action init_connect ""
        The status should equal 0
        The contents of file "$SQL_LOG" should equal "SET GLOBAL \`init_connect\` = '';"
      End
      It "resets to DEFAULT on $1 without replaying the ConfigMap"
        action=$1
        touch "$user_dir/init_connect.cnf"
        When call run_action init_connect
        The status should equal 0
        The contents of file "$SQL_LOG" should equal 'SET GLOBAL `init_connect` = DEFAULT;'
      End
    End

    Describe "reject before execution"
      Parameters
        empty ""
        dotted 'unknown.key'
        whitespace 'bad key'
        separator 'key;bad'
        slash 'invalid/token'
        oversized '01234567890123456789012345678901234567890123456789012345678901234'
      End
      It "does not echo an invalid key ($1)"
        When call run_action "$2" 7
        The status should equal 112
        The stderr should equal "unsupported or invalid dynamic parameter"
        The contents of file "$SQL_LOG" should equal ""
      End
    End

    Describe "known non-dynamic parameter"
      Parameters
        back_log
        log_error_verbosity
        secure_timestamp
      End
      It "rejects $1 with a prefix without tr or cut"
        action_path="$ACTION_DIR/bin"
        When call run_action "$1" 1
        The status should equal 112
        The stderr should equal "$1: unsupported dynamic parameter"
        The contents of file "$SQL_LOG" should equal ""
      End
    End

    Describe "unsafe input"
      Parameters
        'bad\nrpl_semi_sync_slave_enabled=0'
        'bad\rvalue'
        'bad\tvalue'
        'value\177'
        '[mysqld]'
        'bad[section]value'
      End
      It "rejects unsafe characters before writing the mapper input"
        value=$(printf '%b' "$1")
        When call run_action init_connect "$value"
        The status should equal 112
        The stderr should equal "init_connect: parameter value contains unsafe control or section characters"
        The contents of file "$SQL_LOG" should equal ""
      End
    End

    Describe "client error classification"
      Parameters
        1193 112 'engine rejected assignment'
        1231 112 'engine rejected assignment'
        1232 112 'engine rejected assignment'
        1064 112 'engine rejected assignment'
        1238 112 'engine rejected assignment'
        1228 112 'engine rejected assignment'
        1045 1 'engine execution failed'
        1227 1 'engine execution failed'
        2002 1 'engine execution failed'
        2003 1 'engine execution failed'
        2006 1 'engine execution failed'
        2013 1 'engine execution failed'
        9999 1 'engine execution failed'
      End
      It "classifies ERROR $1 and ignores other client output"
        export MOCK_ERROR="ERROR $1 (HY000): bad value SecretToken2026
ERROR 1231 (42000): secondary failure"
        When call run_action long_query_time 3
        The status should equal "$2"
        The stderr should equal "long_query_time: $3 (ERROR $1)"
        The path "$user_dir/long_query_time.cnf" should not be exist
      End
    End

    Describe "untrusted client errors"
      Parameters
        'client failed'
        'ERROR 1231secret: invalid'
        'noise ERROR 1231'
      End
      It "emits no raw client diagnostic"
        export MOCK_ERROR="$1"
        When call run_action long_query_time 3
        The status should equal 1
        The stderr should equal 'long_query_time: mariadb client execution failed'
      End
    End

    It "does not infer a rejection from interrupted client output"
      export MOCK_RC=143 MOCK_ERROR="ERROR 1231 (42000): interrupted"
      When call run_action sql_mode invalid
      The status should equal 1
      The stderr should equal 'sql_mode: mariadb client execution failed'
    End

    Describe "idempotent reset"
      Parameters
        bare ""
        first " at line 1"
        other " at line 27"
      End
      It "removes the override only for a matching ERROR 1193 ($1)"
        export MOCK_ERROR="ERROR 1193 (HY000)$2: Unknown system variable 'init_connect'"
        touch "$user_dir/init_connect.cnf"
        When call run_action init_connect
        The status should equal 0
        The path "$user_dir/init_connect.cnf" should not be exist
      End
    End

    It "keeps the override for a different missing variable"
      export MOCK_ERROR="ERROR 1193 (HY000): Unknown system variable 'other'"
      touch "$user_dir/init_connect.cnf"
      When call run_action init_connect
      The status should equal 112
      The stderr should equal 'init_connect: engine rejected reset (ERROR 1193)'
      The path "$user_dir/init_connect.cnf" should be exist
    End

    Describe "EXIT trap"
      Parameters
        /bin/sh
        /bin/bash
      End
      It "forces OutcomeUnknown on $1 nounset even without tr or cut"
        unset MARIADB_ROOT_PASSWORD
        action_shell=$1
        action=cmpd
        action_path="$ACTION_DIR/bin"
        When call run_action long-query-time 2
        The status should equal 1
        The stderr should equal 'long_query_time: unexpected internal failure during reconfigure execution'
      End
      It "does not trust an early exit 0 in a sourced script under $1"
        action_shell=$1
        printf 'echo RawFailure >&2\nexit 0\n' > "$ACTION_DIR/scripts/replication-mode-mapper.sh"
        When call run_action long_query_time 2
        The status should equal 1
        The stderr should equal 'long_query_time: unexpected internal failure during reconfigure execution'
      End
      It "sanitizes a missing command in a sourced script under $1"
        action_shell=$1
        printf 'missing_command_reconfigure\n' > "$ACTION_DIR/scripts/replication-mode-mapper.sh"
        When call run_action long_query_time 2
        The status should equal 1
        The stderr should equal 'long_query_time: unexpected internal failure during reconfigure execution'
      End
    End

    It "reports an unavailable client after resolving the key"
      action_path="$ACTION_DIR/empty"
      action=cmpd
      When call run_action sql_mode abc
      The status should equal 1
      The stderr should equal 'sql_mode: mariadb client unavailable'
    End

    It "writes an explicit empty override"
      When call run_action init_connect ""
      The status should equal 0
      The contents of file "$user_dir/init_connect.cnf" should equal "$(printf '[mysqld]\ninit_connect = ')"
    End

    It "escapes backslashes and single quotes in a SQL string literal"
      When call run_action init_connect "v\\'; SELECT 1; -- "
      The status should equal 0
      The contents of file "$SQL_LOG" should equal "SET GLOBAL \`init_connect\` = 'v\\\\''; SELECT 1; -- ';"
    End

    It "uses the rendered mount path without MARIADB_DATADIR and converts size suffixes"
      unset MARIADB_DATADIR
      When call run_action innodb_buffer_pool_size 128M
      The status should equal 0
      The contents of file "$rendered/custom/runtime-overrides.d/innodb_buffer_pool_size.cnf" should include 'innodb_buffer_pool_size = 134217728'
    End

    It "classifies persistence failure after SQL success as unknown"
      chmod 0555 "$user_dir"
      When call run_action long_query_time 2
      The status should equal 1
      The stderr should equal "long_query_time: failed to persist runtime override"
      The contents of file "$SQL_LOG" should equal 'SET GLOBAL `long_query_time` = 2;'
    End

    It "cleans temporary overrides on rename failure"
      printf '#!/bin/sh\necho RawFailure >&2\nexit 1\n' > "$ACTION_DIR/bin/mv"
      chmod +x "$ACTION_DIR/bin/mv"
      When call run_action long_query_time 2
      The status should equal 1
      The stderr should equal "long_query_time: failed to persist runtime override"
      The directory "$user_dir" should be empty directory
    End

    It "does not treat a directory at the target path as a successful removal"
      mkdir "$user_dir/long_query_time.cnf"
      When call run_action long_query_time
      The status should equal 1
      The stderr should equal "long_query_time: failed to remove runtime override"
    End

    It "can delete a historical read_only override without SQL or a client"
      touch "$user_dir/read_only.cnf"
      rm "$ACTION_DIR/bin/mariadb"
      When call run_action read-only
      The status should equal 0
      The contents of file "$SQL_LOG" should equal ""
      The path "$user_dir/read_only.cnf" should not be exist
    End

    It "rejects read_only assignments before opening a writable window"
      When call run_action read_only OFF
      The status should equal 112
      The stderr should equal 'read_only: managed by replication role fencing'
      The contents of file "$SQL_LOG" should equal ""
    End

    It "returns unknown on an inaccessible directory during read_only cleanup"
      chmod 0000 "$user_dir"
      When call run_action read_only
      The status should equal 1
      The stderr should equal 'read_only: failed to remove runtime override'
      The contents of file "$SQL_LOG" should equal ""
    End

    It "does not touch legacy read_only or semisync files when updating another key"
      action=cmpd-replication-semisync
      touch "$user_dir/read_only.cnf"
      When call run_action long_query_time 2
      The status should equal 0
      The contents of file "$SQL_LOG" should equal 'SET GLOBAL `long_query_time` = 2;'
      The path "$user_dir/read_only.cnf" should be exist
      The path "$user_dir/$switch.cnf" should not be exist
    End

    It "keeps standalone read_only behavior"
      action=cmpd
      When call run_action read_only
      The status should equal 0
      The contents of file "$SQL_LOG" should equal 'SET GLOBAL `read_only` = DEFAULT;'
    End

    Describe "mapper execution failures"
      Parameters
        2
        4
        5
      End
      It "maps mapper rc=$1 to unknown without exposing diagnostics"
        printf 'apply_replication_mode_mapping() { echo RawFailure >&2; return %s; }\n' "$1" > "$ACTION_DIR/scripts/replication-mode-mapper.sh"
        When call run_action long_query_time 2
        The status should equal 1
        The stderr should equal "long_query_time: replication mode mapping failed"
        The contents of file "$SQL_LOG" should equal ""
      End
    End

    It "validates the mode even on a reset with no mapper input"
      exec_env="$ACTION_DIR/invalid.env"
      printf 'MARIADB_REPLICATION_MODE=SecretToken2026\n' > "$exec_env"
      When call run_action "$switch"
      The status should equal 1
      The stderr should equal "$switch: invalid configured replication mode"
      The contents of file "$SQL_LOG" should equal ""
    End

    Describe "managed modes"
      Parameters
        async True
        semisync off
      End
      It "rejects a conflicting $1 switch before SQL"
        action="cmpd-replication-$1"
        When call run_action "$switch" "$2"
        The status should equal 112
        The stderr should equal "$switch: conflicts with configured replication mode"
        The contents of file "$SQL_LOG" should equal ""
      End
      It "tunes only the requested timeout in $1"
        action="cmpd-replication-$1"
        When call run_action rpl_semi_sync_master_timeout 25000
        The status should equal 0
        The contents of file "$SQL_LOG" should equal 'SET GLOBAL `rpl_semi_sync_master_timeout` = 25000;'
        The contents of file "$user_dir/rpl_semi_sync_master_timeout.cnf" should include 'rpl_semi_sync_master_timeout = 25000'
      End
      It "resets timeout to the $1 baseline without invoking the mapper"
        action="cmpd-replication-$1"
        printf 'exit 3\n' > "$ACTION_DIR/scripts/replication-mode-mapper.sh"
        touch "$user_dir/rpl_semi_sync_master_timeout.cnf"
        When call run_action rpl_semi_sync_master_timeout
        The status should equal 0
        The contents of file "$SQL_LOG" should equal 'SET GLOBAL `rpl_semi_sync_master_timeout` = 10000;'
        The path "$user_dir/rpl_semi_sync_master_timeout.cnf" should not be exist
      End
    End

    It "keeps the requested async switch disabled and clears its user override"
      action=cmpd-replication-async
      touch "$user_dir/$switch.cnf"
      When call run_action "$switch" false
      The status should equal 0
      The contents of file "$SQL_LOG" should equal 'SET GLOBAL `rpl_semi_sync_master_enabled` = 0;'
      The path "$user_dir/$switch.cnf" should not be exist
    End

    It "restores the disabled async switch on deletion"
      action=cmpd-replication-async
      touch "$user_dir/$switch.cnf"
      When call run_action "$switch"
      The status should equal 0
      The contents of file "$SQL_LOG" should equal 'SET GLOBAL `rpl_semi_sync_master_enabled` = 0;'
      The path "$user_dir/$switch.cnf" should not be exist
    End

    It "rejects a semisync switch reset before any SQL when replication is not ready"
      action=cmpd-replication-semisync
      touch "$user_dir/$switch.cnf"
      When call run_action "$switch"
      The status should equal 1
      The stderr should equal "$switch: replication role not converged for semisync switch update"
      The contents of file "$SQL_LOG" should equal ""
      The path "$user_dir/$switch.cnf" should be exist
    End

    setup_role() {
      action=cmpd-replication-semisync
      export MOCK_ROLE="$1"
      touch "$MARIADB_DATADIR/.replication-ready" "$user_dir/$switch.cnf"
      case "$1" in
        primary)
          touch "$MARIADB_DATADIR/.primary-read-write-ready"
          export MOCK_RO=OFF MOCK_MASTER=ON MOCK_SLAVE=OFF ;;
        secondary)
          touch "$MARIADB_DATADIR/master.info"
          export MOCK_RO=NO_LOCK_NO_ADMIN MOCK_MASTER=0 MOCK_SLAVE=1 ;;
      esac
    }

    Describe "semisync switch convergence"
      Parameters
        primary 1 0
        secondary 0 1
      End
      It "applies and verifies the $1 shape on a matching assignment"
        setup_role "$1"
        When call run_action "$switch" tRuE
        The status should equal 0
        The contents of file "$SQL_LOG" should include "SET GLOBAL rpl_semi_sync_master_enabled = $2; SET GLOBAL rpl_semi_sync_slave_enabled = $3;"
        The contents of file "$SQL_LOG" should include "@@global.rpl_semi_sync_slave_enabled"
        The path "$user_dir/$switch.cnf" should not be exist
      End
      It "restores $1 shape on a switch reset"
        switch=rpl_semi_sync_slave_enabled
        setup_role "$1"
        When call run_action "$switch"
        The status should equal 0
        The contents of file "$SQL_LOG" should include "SET GLOBAL rpl_semi_sync_master_enabled = $2; SET GLOBAL rpl_semi_sync_slave_enabled = $3;"
        The path "$user_dir/$switch.cnf" should not be exist
      End
    End

    Describe "unconverged semisync roles"
      Parameters
        primary missing-ready
        primary missing-writable
        primary stale-master
        primary read-only
        primary other-role
        primary readback-master
        secondary missing-ready
        secondary missing-master
        secondary writable-marker
        secondary writable
        secondary io-thread
        secondary sql-thread
        secondary io-error
        secondary sql-error
        secondary readback-slave
      End
      It "returns unknown on $1 $2 without clearing the override"
        setup_role "$1"
        case "$2" in
          missing-ready) rm "$MARIADB_DATADIR/.replication-ready" ;;
          missing-writable) rm "$MARIADB_DATADIR/.primary-read-write-ready" ;;
          stale-master) touch "$MARIADB_DATADIR/master.info" ;;
          missing-master) rm "$MARIADB_DATADIR/master.info" ;;
          writable-marker) touch "$MARIADB_DATADIR/.primary-read-write-ready" ;;
          other-role) export MOCK_ROLE=initializing ;;
          read-only) export MOCK_RO=1 ;;
          writable) export MOCK_RO=0 ;;
          io-thread) export MOCK_IO=Connecting ;;
          sql-thread) export MOCK_SQL=No ;;
          io-error) export MOCK_IO_ERR=100 ;;
          sql-error) export MOCK_SQL_ERR=1 ;;
          readback-master) export MOCK_MASTER=OFF ;;
          readback-slave) export MOCK_SLAVE=OFF ;;
        esac
        When call run_action "$switch"
        The status should equal 1
        The stderr should equal "$switch: replication role not converged for semisync switch update"
        The path "$user_dir/$switch.cnf" should be exist
      End
    End
  End

  Describe "Regression: KB-managed config has NO !includedir (alpha.84 v1 parser FAIL)"
    It "config/mariadb-semisync.tpl does NOT contain !includedir (mariadbd loads via --defaults-extra-file instead)"
      # alpha.84 v1 put !includedir into KB-managed my.cnf, which KB
      # ParametersDefinition's strict INI parser rejected. alpha.86
      # keeps !includedir OUT of this file (only in the PVC loader).
      When call grep -c '!includedir' "${SEMISYNC_CFG}"
      The status should be failure
      The output should equal "0"
    End

    It "config/mariadb-semisync.tpl content remains pure INI (no bang directives)"
      When call grep -c '^!' "${SEMISYNC_CFG}"
      The status should be failure
      The output should equal "0"
    End
  End

  Describe "Parameter effect-scope source still includes T6 target params"
    It "slow_query_log is in dynamicParameters in the effect-scope file"
      When call grep -c '^[[:space:]]*-[[:space:]]*slow_query_log[[:space:]]*$' "${EFFECT_SCOPE}"
      The status should be success
      The output should equal "1"
    End

    It "long_query_time is in dynamicParameters in the effect-scope file"
      When call grep -c '^[[:space:]]*-[[:space:]]*long_query_time[[:space:]]*$' "${EFFECT_SCOPE}"
      The status should be success
      The output should equal "1"
    End
  End

  Describe "Parameter effect-scope rejects params invalid for MariaDB"
    # Runtime-confirmed on mariadb:11.4 (2026-07-06):
    #   log_error_verbosity -> `unknown variable`, mariadbd exits rc=7 (MySQL-only)
    #   secure_timestamp     -> `ERROR 1238 ... read only variable` (static, not dynamic)
    param_section() {
      # Print all matching section headers so duplicate classifications are visible.
      awk -v want="$1" '
        /^[A-Za-z].*:[[:space:]]*$/ { section = $1; sub(/:$/, "", section) }
        $0 ~ "^[[:space:]]*-[[:space:]]*" want "[[:space:]]*$" { print section }
      ' "${EFFECT_SCOPE}"
    }

    It "classifies log_error_verbosity as immutable so KB rejects it before config write/restart"
      When call param_section "log_error_verbosity"
      The output should equal "immutableParameters"
    End

    rendered_pd_immutable_owner() {
      helm template mariadb "${ADDON_ROOT}" --show-only templates/paramsdef.yaml | awk -v want="$1" '
        /^---[[:space:]]*$/ { kind=""; name=""; in_immutable=0; next }
        /^kind:[[:space:]]+ParametersDefinition[[:space:]]*$/ { kind="ParametersDefinition"; next }
        kind == "ParametersDefinition" && /^  name:[[:space:]]+/ && name == "" { name=$2; next }
        kind == "ParametersDefinition" && /^  immutableParameters:[[:space:]]*$/ { in_immutable=1; next }
        in_immutable && /^    -[[:space:]]+log_error_verbosity[[:space:]]*$/ {
          if (name == want) { print "IMMUTABLE"; exit }
        }
        in_immutable && !/^    -[[:space:]]+/ { in_immutable=0 }
      '
    }

    It "renders the standalone PD immutable deny before any reconfigure action"
      When call rendered_pd_immutable_owner "mariadb-standalone-pd"
      The status should be success
      The output should equal "IMMUTABLE"
    End

    It "renders the replication PD immutable deny before any reconfigure action"
      When call rendered_pd_immutable_owner "mariadb-replication-pd"
      The status should be success
      The output should equal "IMMUTABLE"
    End

    It "renders the Galera PD immutable deny before any reconfigure action"
      When call rendered_pd_immutable_owner "mariadb-galera-pd"
      The status should be success
      The output should equal "IMMUTABLE"
    End

    It "classifies secure_timestamp as static, not dynamic (it is a read-only MariaDB variable)"
      When call param_section "secure_timestamp"
      The output should equal "staticParameters"
    End

    It "does not list secure_timestamp under dynamicParameters"
      When call param_section "secure_timestamp"
      The output should not include "dynamicParameters"
    End
  End
End
