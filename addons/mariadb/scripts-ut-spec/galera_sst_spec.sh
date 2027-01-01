# shellcheck shell=bash

Describe "Galera state snapshot transfer"
  Include ../scripts/galera-start.sh

  setup() {
    TEST_DIR=$(mktemp -d)
    export TEST_DIR DATA_DIR="${TEST_DIR}/data" SST_RUN_DIR="${TEST_DIR}/run"
    export GALERA_CONF_FILE="${TEST_DIR}/my.cnf"
    export MARIADB_SST_USER=kb_sst MARIADB_SST_PASSWORD=testonly
    export MARIADB_ROOT_USER=root MARIADB_ROOT_PASSWORD=testroot POD_NAME=galera-0
    SST_CNF="${SST_RUN_DIR}/sst.cnf"
    mkdir -p "$DATA_DIR"
    touch "$GALERA_CONF_FILE"
  }
  cleanup() { command rm -rf "$TEST_DIR"; }
  BeforeEach setup
  AfterEach cleanup

  # Keep the tests independent of the host's MariaDB and user.
  id() { echo 999; }
  chown() { printf '%s\n' "$*" >> "$TEST_DIR/owners"; }
  my_print_defaults() {
    printf '%s\n' "$*" > "$TEST_DIR/my_print_defaults.args"
    [ "$1" = "--defaults-file=$GALERA_CONF_FILE" ] || return 1
    shift
    [ "$*" != "${FAIL_GROUPS:-}" ] || return 1
    if [ "$*" = "--mysqld" ]; then
      set -- mysqld server mysqld-11.4 mariadb mariadb-11.4 mariadbd mariadbd-11.4 client-server galera
    fi
    local group
    for group in "$@"; do
      if [ -f "$TEST_DIR/$group" ]; then cat "$TEST_DIR/$group"; fi
    done
  }

  Describe "effective method"
    Context "server option groups"
      Parameters:value mysqld server mysqld-11.4 mariadb mariadb-11.4 mariadbd mariadbd-11.4 client-server galera
      It "reads the SST method from [$1]"
        echo --wsrep_sst_method=mariabackup > "$TEST_DIR/$1"
        When call resolve_effective_sst_method
        The status should be success
        The output should equal "mariabackup"
        The contents of file "$TEST_DIR/my_print_defaults.args" should equal "--defaults-file=$GALERA_CONF_FILE --mysqld"
      End
    End

    It "applies a later [mariadb-11.4] override to [mysqld]"
      echo --wsrep_sst_method=mariabackup > "$TEST_DIR/mysqld"
      echo --wsrep_sst_method=rsync > "$TEST_DIR/mariadb-11.4"
      When call resolve_effective_sst_method
      The status should be success
      The output should equal "rsync"
    End

    It "keeps rsync when my.cnf is missing"
      command rm "$GALERA_CONF_FILE"
      FAIL_GROUPS="--mysqld"
      When call resolve_effective_sst_method
      The status should be success
      The output should equal "rsync"
    End

    It "fails when an existing my.cnf cannot be parsed"
      FAIL_GROUPS="--mysqld"
      When call resolve_effective_sst_method
      The status should be failure
      The output should equal ""
    End

    Parameters
      "--port=3306" "--max-connections=10" "rsync"
      "--wsrep_sst_method=mariabackup" "--port=3306" "mariabackup"
      "--wsrep-sst-method=mariabackup" "--loose_wsrep_sst_method=rsync" "rsync"
      "--wsrep_sst_method=rsync" "--loose-wsrep-sst-method=mariabackup" "mariabackup"
      "--wsrep_sst_method=mariabackup" "--WSREP_SST_METHOD=rsync" "rsync"
      "--wsrep_sst_method=mariabackup" "--LOOSE_WSREP_SST_METHOD=rsync" "rsync"
      "--port=3306" "--WSREP_SST_METHOD=MixedCase" "MixedCase"
    End
    It "takes the last normalized method from mysqld and mariadb ($2)"
      echo "$1" > "$TEST_DIR/mysqld"
      echo "$2" > "$TEST_DIR/mariadb"
      When call resolve_effective_sst_method
      The status should be success
      The output should equal "$3"
    End

    It "keeps [sst] option names case-sensitive"
      echo --CPAT=custom > "$TEST_DIR/sst"
      When call _galera_cnf_value cpat sst
      The status should be success
      The output should equal ""
    End
  End

  Describe "memory-backed SST files"
    It "protects all 19 upstream and flat datadir paths"
      expected='cpat = .*\.pem$\|.*/galera\.cache$\|.*/sst_in_progress$\|.*\.sst$\|.*/gvwstate\.dat$\|.*/grastate\.dat$\|.*\.err$\|.*\.log$\|.*/RPM_UPGRADE_MARKER$\|.*/RPM_UPGRADE_HISTORY$\|.*/\.galera-role$\|.*/\.galera-role\.tmp$\|.*/\.galera-synced$\|.*/\.galera-shutting-down$\|.*/\.galera-bootstrap-pending$\|.*/lost\+found$\|.*/log$\|.*/binlog$\|.*/tmp$'
      When call generate_sst_cnf
      The status should be success
      The contents of file "$SST_CNF" should equal "[mysqld]
wsrep_sst_auth = kb_sst:testonly
[sst]
$expected"
    End

    It "matches protected paths without preserving similarly named databases"
      check_paths() {
        generate_sst_cnf || return 1
        # GNU find matches full paths. Translate Emacs alternation for BSD hosts.
        python3 - "$SST_CNF" <<'PYTEST'
import re, sys
with open(sys.argv[1]) as cnf:
    pattern = next(line.split(" = ", 1)[1].strip() for line in cnf if line.startswith("cpat = "))
matches = re.compile(pattern.replace(r"\|", "|")).fullmatch
for name in ("galera.cache", "sst_in_progress", "gvwstate.dat", "grastate.dat",
             "RPM_UPGRADE_MARKER", "RPM_UPGRADE_HISTORY", ".galera-role", ".galera-role.tmp",
             ".galera-synced", ".galera-shutting-down", ".galera-bootstrap-pending",
             "lost+found", "log", "binlog", "tmp", "cert.pem", "backup.sst", "a.err", "a.log"):
    assert matches("/var/lib/mysql/" + name), name
for path in ("/var/lib/mysql/app_sst_in_progress", "/var/lib/mysql/my_RPM_UPGRADE_MARKER",
             "/var/lib/mysql/app_RPM_UPGRADE_HISTORY", "/var/lib/mysql/old_galera.cache"):
    assert not matches(path), path
PYTEST
      }
      When call check_paths
      The status should be success
    End

    It "restricts the directory and file to the mysql owner"
      id() { echo 0; }
      permissions() {
        generate_sst_cnf || return 1
        ls -ld "$SST_RUN_DIR" | cut -c1-10
        ls -l "$SST_CNF" | cut -c1-10
      }
      When call permissions
      The status should be success
      The output should equal "drwx------
-rw-------"
      The contents of file "$TEST_DIR/owners" should include "mysql:mysql $SST_RUN_DIR"
      The contents of file "$TEST_DIR/owners" should include "mysql:mysql $SST_CNF"
    End

    It "fails if root cannot hand off a file"
      id() { echo 0; }
      chown() { [ "$2" = "$SST_RUN_DIR" ]; }
      When call generate_sst_cnf
      The status should be failure
    End

    Parameters
      "MARIADB_SST_USER" ""
      "MARIADB_SST_PASSWORD" ""
      "MARIADB_SST_USER" "user:name"
      "MARIADB_SST_PASSWORD" 'bad#comment'
      "MARIADB_SST_USER" 'bad;comment'
      "MARIADB_SST_PASSWORD" 'bad\nline'
      "MARIADB_SST_USER" 'bad\rline'
      "MARIADB_SST_USER" 'bad\\name'
      "MARIADB_SST_PASSWORD" 'bad\\pass'
      "MARIADB_SST_USER" "bad'name"
      "MARIADB_SST_PASSWORD" 'bad"pass'
      "MARIADB_SST_USER" 'bad`name'
      "MARIADB_SST_PASSWORD" 'bad pass'
      "MARIADB_SST_USER" 'bad\tname'
      "MARIADB_SST_PASSWORD" 'bad\001pass'
    End
    It "rejects unsafe or invalid $1 ($2)"
      printf -v "$1" '%b' "$2"
      When call generate_sst_cnf
      The status should be failure
      The path "$SST_CNF" should not be exist
    End
  End

  Describe "watcher account reconciliation"
    timeout() {
      cat > "$TEST_DIR/sql"
      [ "$MYSQL_PWD" = "$MARIADB_ROOT_PASSWORD" ] || return 1
      [ "$*" = "2 mariadb --protocol=socket -S /test.sock -uroot" ] || return 1
      return "${DB_STATUS:-0}"
    }

    It "skips a legacy rsync cluster without credentials"
      unset MARIADB_SST_USER MARIADB_SST_PASSWORD
      When call ensure_sst_user_once /test.sock
      The status should be success
      The path "$TEST_DIR/sql" should not be exist
    End

    It "rejects invalid credentials before connecting"
      MARIADB_SST_PASSWORD="bad'pass"
      When call ensure_sst_user_once /test.sock
      The status should equal 1
      The stderr should equal "Galera watcher: WARNING: invalid SST credentials."
      The path "$TEST_DIR/sql" should not be exist
    End

    It "reconciles the local account with replication and session logging disabled"
      When call ensure_sst_user_once /test.sock
      The status should be success
      The contents of file "$TEST_DIR/sql" should equal "SET SESSION wsrep_on=OFF;
SET SESSION sql_log_bin=0;
SET SESSION sql_log_off=1;
SET SESSION slow_query_log=0;
CREATE USER IF NOT EXISTS 'kb_sst'@'localhost' IDENTIFIED BY 'testonly';
ALTER USER 'kb_sst'@'localhost' IDENTIFIED BY 'testonly';
GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR ON *.* TO 'kb_sst'@'localhost';"
    End

    It "returns the client failure so the watcher retries"
      DB_STATUS=7
      When call ensure_sst_user_once /test.sock
      The status should equal 7
    End
  End

  Describe "entrypoint"
    start_node() {
      # Stop the forked watcher after its first tick without touching a host socket.
      local main_depth=$((BASH_SUBSHELL + 1))
      mariadb() { return 1; }
      sleep() { if [ "${BASH_SUBSHELL:-0}" -gt "$main_depth" ]; then exit 0; fi; }
      printf '%s\n' '#!/bin/bash' \
        '[ "$1" = mariadbd ] || exit 3' \
        'printf "%s\n" "$@" > "$TEST_DIR/args"' > "$TEST_DIR/docker-entrypoint.sh"
      chmod +x "$TEST_DIR/docker-entrypoint.sh"
      export PATH="$TEST_DIR:$PATH"
      echo "--wsrep_sst_method=$1" > "$TEST_DIR/mysqld"
      ( trap 'wait' EXIT; main ) >/dev/null || return 1
      sed -n '2p' "$TEST_DIR/args"
    }

    It "puts the memory file first and scrubs PVC residue"
      touch "$DATA_DIR/.galera-sst-auth.cnf"
      When call start_node mariabackup
      The status should be success
      The output should equal "--defaults-extra-file=$SST_CNF"
      The contents of file "$TEST_DIR/args" should include "--ignore-db-dirs=lost+found"
      The contents of file "$TEST_DIR/args" should include "--ignore-db-dirs=log"
      The contents of file "$TEST_DIR/args" should include "--ignore-db-dirs=binlog"
      The contents of file "$TEST_DIR/args" should include "--ignore-db-dirs=tmp"
      The path "$DATA_DIR/.galera-sst-auth.cnf" should not be exist
      The path "$SST_CNF" should be exist
    End

    It "omits mariabackup options on rsync fallback"
      When call start_node rsync
      The status should be success
      The output should include "--wsrep-cluster-address="
      The contents of file "$TEST_DIR/args" should not include "--defaults-extra-file"
      The contents of file "$TEST_DIR/args" should not include "--ignore-db-dirs"
    End

    It "can join an existing rsync cluster without an SST secret"
      unset MARIADB_SST_USER MARIADB_SST_PASSWORD
      mkdir -p "$DATA_DIR/mysql"
      When call start_node rsync
      The status should be success
      The output should include "--wsrep-cluster-address="
      The contents of file "$TEST_DIR/args" should not include "--defaults-extra-file"
      The contents of file "$TEST_DIR/args" should not include "--ignore-db-dirs"
    End

    It "refuses to start mariabackup without a password"
      unset MARIADB_SST_PASSWORD
      When call start_node mariabackup
      The status should be failure
      The path "$TEST_DIR/args" should not be exist
    End

    It "cleans up PVC credentials even when parsing prevents startup"
      touch "$DATA_DIR/.galera-sst-auth.cnf"
      FAIL_GROUPS="--mysqld"
      When call start_node mariabackup
      The status should be failure
      The path "$DATA_DIR/.galera-sst-auth.cnf" should not be exist
      The path "$TEST_DIR/args" should not be exist
    End
  End
End

Describe "Galera SST Helm templates"

  prepare_chart() {
    local addons="${SHELLSPEC_CWD:?}/addons"
    tmp_dir=$(mktemp -d) || return 1
    chart="$tmp_dir/mariadb"
    mkdir "$chart" || return 1
    cp -R "$addons/kblib" "$tmp_dir/" || return 1
    (set -o pipefail
     tar -C "$addons/mariadb" --exclude=charts --exclude=Chart.lock -cf - . | tar -C "$chart" -xf -) || return 1
    helm dependency build --skip-refresh "$chart" >/dev/null || return 1
  }
  cleanup_chart() { rm -rf "${tmp_dir:?}"; }
  BeforeAll prepare_chart
  AfterAll cleanup_chart

  check_templates() {
    helm template mariadb "$chart" > "$tmp_dir/rendered.yaml" || return 1
    ruby -ryaml -e '
      chart, manifest = ARGV
      chart_version = YAML.load_file(chart).fetch("version")
      version = chart_version.tr("+._", "---")
      docs = YAML.load_stream(File.read(manifest)).compact
      lookup = lambda do |kind, name|
        matches = docs.select { |d| d["kind"] == kind && d.dig("metadata", "name") == name }
        abort "expected one #{kind} #{name}" unless matches.size == 1
        matches.first
      end
      config = "mariadb-galera-config-template"
      scripts = "mariadb-galera-scripts"
      data = {}
      ["", "-#{version}"].each do |suffix|
        [config, scripts].each do |base|
          cm = lookup.call("ConfigMap", base + suffix)
          abort "missing keep on #{base + suffix}" unless cm.dig("metadata", "annotations", "helm.sh/resource-policy") == "keep"
          data[base + suffix] = cm.fetch("data")
        end
        expected = suffix.empty? ? "rsync" : "mariabackup"
        abort "unexpected SST method" unless data[config + suffix].fetch("my.cnf").scan(/^wsrep_sst_method\s*=\s*(\S+)/).flatten == [expected]
      end
      abort "scripts differ" unless data[scripts].keys.sort == %w[galera-member-join.sh galera-member-leave.sh galera-prestop.sh galera-roleprobe.sh galera-start.sh] && data[scripts] == data["#{scripts}-#{version}"]
      spec = lookup.call("ComponentDefinition", "mariadb-galera-#{chart_version}").fetch("spec")
      sst = spec.fetch("systemAccounts").find { |a| a["name"] == "kb_sst" }
      abort "wrong kb_sst initialization" unless sst.fetch("initAccount") && !sst.dig("statement", "update")
      action = spec.dig("lifecycleActions", "accountProvision", "exec")
      standalone = lookup.call("ComponentDefinition", "mariadb-#{chart_version}").dig("spec", "lifecycleActions", "accountProvision", "exec")
      abort "expected shared accountProvision" unless action == standalone && action.fetch("command").first(2) == ["/bin/sh", "-c"]
      %w[USER PASSWORD].each do |field|
        var = spec.fetch("vars").find { |v| v["name"] == "MARIADB_SST_#{field}" }
        ref = var.dig("valueFrom", "credentialVarRef")
        key = field == "USER" ? "username" : "password"
        abort "wrong optional SST credential" unless ref["name"] == "kb_sst" && ref["optional"] && ref[key] == "Required"
      end
      runtime = spec.fetch("runtime")
      volume = runtime.fetch("volumes").find { |v| v["name"] == "sst-run" }
      abort "wrong SST tmpfs" unless volume["emptyDir"] == {"medium" => "Memory", "sizeLimit" => "1Mi"}
      mounts = runtime.dig("containers", 0, "volumeMounts")
      abort "missing SST mount" unless mounts.any? { |m| m["name"] == "sst-run" && m["mountPath"] == "/run/mariadb-sst" }
      abort "wrong config binding" unless spec.dig("configs", 0, "name") == "mariadb-galera-config" && spec.dig("configs", 0, "template") == "#{config}-#{version}"
      abort "wrong script binding" unless spec.dig("scripts", 0, "name") == scripts && spec.dig("scripts", 0, "template") == "#{scripts}-#{version}"
      pd = lookup.call("ParametersDefinition", "mariadb-galera-pd").fetch("spec")
      abort "SST must require restart" unless pd.fetch("staticParameters").include?("wsrep_sst_method") && !pd.fetch("dynamicParameters").include?("wsrep_sst_method")
    ' "$chart/Chart.yaml" "$tmp_dir/rendered.yaml"
  }

  It "pins legacy templates to rsync and binds new clusters to versioned mariabackup templates"
    When call check_templates
    The status should be success
  End
End
