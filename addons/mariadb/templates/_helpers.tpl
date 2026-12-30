{{/*
Expand the name of the chart.
*/}}
{{- define "mariadb.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
alpha.89 v1 commit 13 v2 (Helen 2026-05-20, Jack B2 fix msg
`f9433634`) — Helm template-time fail-closed validation of
`.Values.replication.mode`. If the chart user sets the value to
anything other than the accepted set ("" / "async" / "semisync"),
`helm template` / `helm install` / `helm upgrade` aborts with a
clear error BEFORE the manifest is rendered. Without this gate, an
invalid value like `bogus` would render successfully and only fail
at container startup when the seeder runs (correctly fail-closed,
but the diagnosis loop is longer and the bad value is already
written into the rendered CmpD env).

Accepted values:
  ""        — default; remove any previously seeded mode overrides.
  "async"   — install-time mode = async.
  "semisync" — install-time mode = semisync.

Called from `cmpd-replication.yaml` (the only place the value
is consumed). Other CmpDs do not declare the env entry and are not
affected.
*/}}
{{- define "mariadb.replication.mode.validate" -}}
{{- $mode := .Values.replication.mode | default "" -}}
{{- if and $mode (not (has $mode (list "async" "semisync"))) -}}
{{- fail (printf "invalid replication.mode=%q; expected one of \"\", \"async\", \"semisync\" (commit 13 v2 / Jack B2 install-time fail-closed)" $mode) -}}
{{- end -}}
{{- $mode -}}
{{- end -}}

{{/*
Selector labels
*/}}
{{- define "mariadb.selectorLabels" -}}
app.kubernetes.io/name: {{ include "mariadb.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "mariadb.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "mariadb.labels" -}}
helm.sh/chart: {{ include "mariadb.chart" . }}
{{ include "mariadb.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Define image
*/}}
{{- define "mariadb.repository" -}}
{{ .Values.image.registry | default "docker.io" }}/{{ .Values.image.repository }}
{{- end }}

{{/* Lifecycle actions share kb-agent with reconfigure and need the engine's client. */}}
{{- define "mariadb.cmpv.engineImages" -}}
{{- $image := printf "%s:%s" (include "mariadb.repository" .ctx) .version -}}
mariadb: {{ $image }}
{{- range $action := list "accountProvision" "roleProbe" "memberJoin" "memberLeave" "switchover" }}
{{ $action }}: {{ $image }}
{{- end -}}
{{- end -}}

{{- define "exporter.repository" -}}
{{ .Values.image.registry | default "docker.io" }}/{{ .Values.image.prom.exporter.repository}}
{{- end }}

{{- define "exporter.image" -}}
{{ .Values.image.registry | default "docker.io" }}/{{ .Values.image.prom.exporter.repository}}:{{.Values.image.prom.exporter.tag}}
{{- end }}

{{/*
Common annotations
*/}}
{{- define "mariadb.annotations" -}}
{{ include "kblib.helm.resourcePolicy" . }}
{{ include "mariadb.apiVersion" . }}
{{- end }}

{{/*
API version annotation
*/}}
{{- define "mariadb.apiVersion" -}}
kubeblocks.io/crd-api-version: apps.kubeblocks.io/v1
{{- end }}

{{/*
Define mariadb component definition name
*/}}
{{- define "mariadb.cmpdName" -}}
mariadb-{{ .Chart.Version }}
{{- end -}}

{{/*
Define mariadb-replication component definition name
*/}}
{{- define "mariadb.replication.cmpdName" -}}
mariadb-replication-merged-{{ .Chart.Version }}
{{- end -}}

{{/*
Define mariadb-galera component definition name
*/}}
{{- define "mariadb.galera.cmpdName" -}}
mariadb-galera-{{ .Chart.Version }}
{{- end -}}

{{/*
Define mariadb component definition regular expression name prefix
*/}}
{{- define "mariadb.cmpdRegexpPattern" -}}
^mariadb-
{{- end -}}

{{/*
Define mariadb standalone component definition regular expression name prefix
(matches only standalone cmpd, not replication or galera)
*/}}
{{- define "mariadb.standalone.cmpdRegexpPattern" -}}
^mariadb-[0-9]
{{- end -}}

{{/*
Define mariadb-replication component definition regular expression name prefix
*/}}
{{- define "mariadb.replication.cmpdRegexpPattern" -}}
^mariadb-replication-merged-
{{- end -}}

{{/*
Define mariadb-galera component definition regular expression name prefix
*/}}
{{- define "mariadb.galera.cmpdRegexpPattern" -}}
^mariadb-galera-
{{- end -}}

{{/*
Define versioned replication script configmap name.
*/}}
{{- define "mariadb.replication.scriptConfigMapName" -}}
{{- $version := .Chart.Version | replace "+" "-" | replace "." "-" | replace "_" "-" -}}
{{- printf "mariadb-replication-scripts-%s" $version | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Define galera script configmap name. Single source for the galera scripts CM
referenced from configmap-scripts-galera.yaml and cmpd-galera.yaml. Per
docs/addon-api/01-define-scope.md the resource name must come from one helper
so that multiple template files do not each stitch the same literal.
*/}}
{{- define "mariadb.galera.scriptConfigMapName" -}}
mariadb-galera-scripts
{{- end -}}

{{- define "mariadb.lifecycleActions.accountProvision" -}}
accountProvision:
  exec:
    container: mariadb
    command:
      - /bin/sh
      - -c
      - |
        set -e
        ALL_DB='*.*'
        # Two-stage escaping. sql_escape makes a value safe inside a
        # single-quoted SQL string literal (backslash first, then quote —
        # under default sql_mode a trailing backslash would escape the
        # closing quote; an embedded quote would break out of the literal
        # and inject SQL). sed_repl_escape then makes the SQL-escaped value
        # safe as a sed replacement with the '|' delimiter (escape
        # backslash, ampersand, and the delimiter). The previous version
        # only did sed-replacement escaping, so a password containing a
        # quote broke provisioning or injected SQL.
        sql_escape() {
          printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e "s/'/''/g"
        }
        sed_repl_escape() {
          printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'
        }
        account_name="$(sed_repl_escape "$(sql_escape "${KB_ACCOUNT_NAME}")")"
        account_password="$(sed_repl_escape "$(sql_escape "${KB_ACCOUNT_PASSWORD}")")"
        all_db="$(sed_repl_escape "${ALL_DB}")"
        statement="$(
          printf '%s' "${KB_ACCOUNT_STATEMENT}" | sed \
            -e "s|\${KB_ACCOUNT_NAME}|${account_name}|g" \
            -e "s|\${KB_ACCOUNT_PASSWORD}|${account_password}|g" \
            -e "s|\${ALL_DB}|${all_db}|g"
        )"
        mariadb -u"${MARIADB_ROOT_USER}" -p"${MARIADB_ROOT_PASSWORD}" -P3306 -h127.0.0.1 -e "${statement}"
{{- end -}}

{{/* Each Exec invocation handles one key. Only replication owns a PVC layer. */}}
{{- define "mariadb.config.reconfigureAction" -}}
{{- include "mariadb.config.reconfigureExec" (dict "root" . "persist" false) -}}
{{- end -}}

{{- define "mariadb.config.reconfigureAction.persisted" -}}
{{- include "mariadb.config.reconfigureExec" (dict "root" . "persist" true) -}}
{{- end -}}

{{- define "mariadb.config.reconfigureExec" -}}
{{- $pd := .root.Files.Get "config/mariadb-config-effect-scope.yaml" | fromYaml }}
reconfigure:
  exec:
    container: mariadb
{{- if .persist }}
    env:
      - name: MARIADB_REPLICATION_MODE
        value: {{ include "mariadb.replication.mode.validate" .root | quote }}
{{- end }}
    command:
      - /bin/sh
      - -c
      - |
        exec 3>&2 2>/dev/null
        ACTION_DONE=0
        DIAG_EMITTED=0
        EXIT_CODE=""
        DIAG_KEY=""
{{- if .persist }}
        parameter_file=""
        override_tmp=""
{{- end }}

        # Only these builtins can send a diagnostic to KBAgent.
        emit_diag() {
          if [ -n "$DIAG_KEY" ]; then
            printf '%s: %s\n' "$DIAG_KEY" "$1" >&3
          else
            printf '%s\n' "$1" >&3
          fi
          DIAG_EMITTED=1
        }
        die_rejected() {
          EXIT_CODE=112
          emit_diag "$1"
          exit 112
        }
        die_unknown() {
          EXIT_CODE=1
          emit_diag "$1"
          exit 1
        }
        finish_ok() {
          ACTION_DONE=1
          exit 0
        }

        # Some shells report $?=0 after a nounset abort. Only finish_ok
        # can attest that both SQL and any required file change completed.
        cleanup_on_exit() {
          trap - EXIT
{{- if .persist }}
          [ -n "$parameter_file" ] && rm -f "$parameter_file" || true
          [ -n "$override_tmp" ] && rm -f "$override_tmp" || true
{{- end }}
          [ "$ACTION_DONE" -eq 1 ] && exit 0
          if [ "$DIAG_EMITTED" -eq 1 ] && [ -n "$EXIT_CODE" ]; then
            exit "$EXIT_CODE"
          fi
          emit_diag "unexpected internal failure during reconfigure execution"
          exit 1
        }
        trap cleanup_on_exit EXIT
        set -eu
        export LC_ALL=C

        if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
          die_rejected "expected 1 or 2 arguments"
        fi
        param_name="$1"
        [ "${#param_name}" -le 64 ] || die_rejected "unsupported or invalid dynamic parameter"
        case "$param_name" in
          ''|*[!A-Za-z0-9_.-]*) die_rejected "unsupported or invalid dynamic parameter" ;;
        esac
        while :; do
          case "$param_name" in
            *-*) param_name="${param_name%%-*}_${param_name#*-}" ;;
            *) break ;;
          esac
        done

        # Never echo an unrecognized argv token, even when it looks like a key.
        case "$param_name" in
{{- range (get $pd "dynamicParameters") }}
          {{ . }}) DIAG_KEY="{{ . }}" ;;
{{- end }}
{{- range (concat (get $pd "staticParameters") (get $pd "immutableParameters")) }}
          {{ . }}) DIAG_KEY="{{ . }}"; die_rejected "unsupported dynamic parameter" ;;
{{- end }}
          *) die_rejected "unsupported or invalid dynamic parameter" ;;
        esac

{{- if .persist }}
        DATA_DIR="${MARIADB_DATADIR:-{{ .root.Values.dataMountPath }}}"
        USER_OVERRIDES_DIR="$DATA_DIR/runtime-overrides.d"
        override_dir_accessible() {
          [ -d "$1" ] && [ -r "$1" ] && [ -w "$1" ] && [ -x "$1" ]
        }
        remove_override_file() {
          override_dir_accessible "$1" || return 1
          rm -f "$1/$2"
        }
        remove_user_override() {
          remove_override_file "$USER_OVERRIDES_DIR" "$param_name.cnf" ||
            die_unknown "failed to remove runtime override"
          finish_ok
        }

        # Syncer owns read_only. A historical override can be removed
        # without setting DEFAULT, which would open writes on a replica.
        if [ "$param_name" = read_only ] && [ "$#" -eq 2 ]; then
          die_rejected "managed by replication role fencing"
        fi
        mode="${MARIADB_REPLICATION_MODE:-}"
        case "$mode" in
          ""|async|semisync) ;;
          *) die_unknown "invalid configured replication mode" ;;
        esac
        if [ "$param_name" = read_only ]; then
          remove_user_override
        fi
{{- end }}

        is_safe_param_value() {
          case "$1" in
            *[[:cntrl:]]*|*'['*']'*) return 1 ;;
          esac
        }
        if [ "$#" -eq 2 ]; then
          param_value="$2"
          is_safe_param_value "$param_value" ||
            die_rejected "parameter value contains unsafe control or section characters"
{{- if .persist }}
          # Validate before writing the single name=value line. An empty file
          # means full mode derivation to the mapper, never a parameter reset.
          [ -r /scripts/replication-mode-mapper.sh ] || die_unknown "replication mode mapping failed"
          # shellcheck disable=SC1091
          __SOURCED__=1 . /scripts/replication-mode-mapper.sh
          parameter_file=$(mktemp) || die_unknown "replication mode mapping failed"
          printf '%s=%s\n' "$param_name" "$param_value" > "$parameter_file" ||
            die_unknown "replication mode mapping failed"
          mapper_rc=0
          apply_replication_mode_mapping "${parameter_file}" || mapper_rc=$?
          case "$mapper_rc" in
            0) ;;
            3) die_rejected "conflicts with configured replication mode" ;;
            *) die_unknown "replication mode mapping failed" ;;
          esac
{{- end }}
        fi

        if command -v mariadb >/dev/null 2>&1; then
          MARIADB_CLI=mariadb
        elif [ -x /tools/mysql-client/bin/mariadb ]; then
          MARIADB_CLI=/tools/mysql-client/bin/mariadb
        else
          die_unknown "mariadb client unavailable"
        fi
        # Check credentials in the parent shell so nounset reaches the EXIT trap.
        : "${MARIADB_ROOT_PASSWORD}"
        mariadb_exec() {
          "$MARIADB_CLI" --user="${MARIADB_INTERNAL_ROOT_USER:-kb_internal_root}" \
            --password="$MARIADB_ROOT_PASSWORD" --host=127.0.0.1 -P 3306 "${2:--NBe}" "$1"
        }

{{- if .persist }}
        apply_semisync_role() {
          [ -f "$DATA_DIR/.replication-ready" ] || return 1
          role=$("${SYNCERCTL_BIN:-/tools/syncerctl}" --host 127.0.0.1 --port "${SYNCERCTL_PORT:-3601}" getrole) || return 1
          read_only=$(mariadb_exec 'SELECT UPPER(CAST(@@global.read_only AS CHAR));') || return 1
          case "$role" in
            primary)
              [ -f "$DATA_DIR/.primary-read-write-ready" ] && [ ! -f "$DATA_DIR/master.info" ] || return 1
              case "$read_only" in 0|OFF) ;; *) return 1 ;; esac
              master=1
              slave=0 ;;
            secondary)
              [ ! -f "$DATA_DIR/.primary-read-write-ready" ] && [ -f "$DATA_DIR/master.info" ] || return 1
              case "$read_only" in 1|ON|NO_LOCK|NO_LOCK_NO_ADMIN) ;; *) return 1 ;; esac
              status=$(mariadb_exec 'SHOW SLAVE STATUS' -Ee) || return 1
              printf '%s\n' "$status" | awk '
                $1 == "Slave_IO_Running:"  { io = ($2 == "Yes") }
                $1 == "Slave_SQL_Running:" { sql = ($2 == "Yes") }
                $1 == "Last_IO_Errno:"     { io_ok = ($2 ~ /^0$/) }
                $1 == "Last_SQL_Errno:"    { sql_ok = ($2 ~ /^0$/) }
                END { exit !(io && sql && io_ok && sql_ok) }
              ' || return 1
              master=0
              slave=1 ;;
            *) return 1 ;;
          esac
          mariadb_exec "SET GLOBAL rpl_semi_sync_master_enabled = $master; SET GLOBAL rpl_semi_sync_slave_enabled = $slave;" >/dev/null || return 1
          master_value=$(mariadb_exec 'SELECT UPPER(CAST(@@global.rpl_semi_sync_master_enabled AS CHAR));') || return 1
          slave_value=$(mariadb_exec 'SELECT UPPER(CAST(@@global.rpl_semi_sync_slave_enabled AS CHAR));') || return 1
          case "$master:$master_value" in 1:1|1:ON|0:0|0:OFF) ;; *) return 1 ;; esac
          case "$slave:$slave_value" in 1:1|1:ON|0:0|0:OFF) ;; *) return 1 ;; esac
        }

        managed_switch=0
        case "$mode:$param_name" in
          semisync:rpl_semi_sync_master_enabled|semisync:rpl_semi_sync_slave_enabled)
            apply_semisync_role || die_unknown "replication role not converged for semisync switch update"
            remove_user_override ;;
          async:rpl_semi_sync_master_enabled|async:rpl_semi_sync_slave_enabled)
            managed_switch=1 ;;
        esac
{{- end }}

        # Preserve size conversion and SQL literal escaping for assignments.
        to_numeric_value() {
          case "$1" in
            *[Kk]|*[Kk][Bb]) multiplier=1024 ;;
            *[Mm]|*[Mm][Bb]) multiplier=1048576 ;;
            *[Gg]|*[Gg][Bb]) multiplier=1073741824 ;;
            *) multiplier=1 ;;
          esac
          base="$1"
          if [ "$multiplier" -ne 1 ]; then
            base="${base%[Bb]}"
            base="${base%?}"
            case "$base" in *.*) return 1 ;; esac
          fi
          case "$base" in ''|.|*[!0-9.]*|*.*.*) return 1 ;; esac
          if [ "$multiplier" -eq 1 ]; then
            sql_value="$base"
          else
            sql_value=$(expr "$base" \* "$multiplier") || [ "$sql_value" = 0 ] ||
              die_unknown "failed to convert parameter value"
          fi
        }

        operation=assignment
        if [ "$#" -eq 1 ]; then
          operation=reset
          sql_value=DEFAULT
        elif to_numeric_value "$param_value"; then
{{- if .persist }}
          persist_quoted="$sql_value"
{{- else }}
          :
{{- end }}
        else
          escaped_value=$(printf '%s' "$param_value" | sed -e 's/\\/\\\\/g' -e "s/'/''/g")
          sql_value="'$escaped_value'"
{{- if .persist }}
          case "$param_value" in
            *[[:space:]\#\;]*|*\\*|*\"*|*\'*)
              persist_escaped=$(printf '%s' "$param_value" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
              persist_quoted="\"$persist_escaped\"" ;;
            *) persist_quoted="$param_value" ;;
          esac
{{- end }}
        fi
{{- if .persist }}
        if [ "$managed_switch" -eq 1 ]; then
          sql_value=0
        elif [ -n "$mode" ] && [ "$param_name" = rpl_semi_sync_master_timeout ] && [ "$#" -eq 1 ]; then
          sql_value=10000
        fi
{{- end }}

        client_rc=0
        output=$(mariadb_exec "SET GLOBAL \`$param_name\` = $sql_value;" 2>&1) || client_rc=$?
        if [ "$client_rc" -ne 0 ]; then
          # A timeout, failure to exec or signal can leave partial output.
          [ "$client_rc" -lt 124 ] || die_unknown "mariadb client execution failed"
          # Match the first client error, never an echoed SQL fragment.
          error_line=$(printf '%s\n' "$output" | sed -n '/^ERROR /{
            s/ at line [0-9][0-9]*:/:/
            p
            q
          }')
          error_code="${error_line#ERROR }"
          error_code="${error_code%% *}"
          case "$error_code" in
            ''|*[!0-9]*|??????*) die_unknown "mariadb client execution failed" ;;
          esac
          case "$operation:$error_line" in
            "reset:ERROR 1193 ("*"): Unknown system variable '$param_name'") : ;;
            *)
              case "$error_code" in
                1193|1231|1232|1064|1238|1228)
                  die_rejected "engine rejected $operation (ERROR $error_code)" ;;
                *) die_unknown "engine execution failed (ERROR $error_code)" ;;
              esac ;;
          esac
        fi

{{- if .persist }}
        if [ "$#" -eq 1 ] || [ "$managed_switch" -eq 1 ]; then
          remove_user_override
        fi

        # Publish only after SQL succeeds. Failures here leave the runtime
        # changed, so they cannot safely trigger an automatic rollback.
        persist_override() {
          mkdir -p "$USER_OVERRIDES_DIR" && override_dir_accessible "$USER_OVERRIDES_DIR" || return 1
          override_file="$USER_OVERRIDES_DIR/$param_name.cnf"
          [ ! -e "$override_file" ] || [ -f "$override_file" ] || return 1
          override_tmp="$override_file.tmp.$$"
          printf '[mysqld]\n%s = %s\n' "$param_name" "$persist_quoted" > "$override_tmp" || return 1
          compare_rc=1
          if [ -f "$override_file" ]; then
            compare_rc=0
            cmp -s "${override_tmp}" "${override_file}" || compare_rc=$?
          fi
          case "$compare_rc" in
            0) rm -f "$override_tmp" || return 1 ;;
            1) mv "$override_tmp" "$override_file" || return 1 ;;
            *) return 1 ;;
          esac
          override_tmp=""
        }
        persist_override || die_unknown "failed to persist runtime override"
{{- end }}
        finish_ok
      - reconfigure
{{- end -}}

{{/*
Syncer image (alpha.91, Helen 2026-05-24): use image.syncer.registry
with docker.io default, INDEPENDENT of image.registry. The syncer
image (apecloud/syncer:mariadb-isspromoted-fix-*) lives on docker.io
under apecloud/, while the engine image (mariadb:11.4.10) lives at
docker.io/mariadb. When users override image.registry to a mirror
like apecloud-registry.cn-zhangjiakou.cr.aliyuncs.com for engine
images, syncer must still resolve to the registry where the
mariadb-aware syncer tag actually exists. Falls back to
image.registry (then docker.io) when image.syncer.registry not set,
preserving alpha.90 behavior for installations that don't override
registries.
*/}}
{{- define "mariadb.syncer.image" -}}
{{ .Values.image.syncer.registry | default (.Values.image.registry | default "docker.io") }}/{{ .Values.image.syncer.repository }}:{{ .Values.image.syncer.tag }}
{{- end -}}

{{/*
System accounts for standalone
*/}}
{{- define "mariadb.spec.systemAccounts" -}}
systemAccounts:
  - name: root
    initAccount: true
    passwordGenerationPolicy:
      length: 10
      numDigits: 3
      numSymbols: 4
      letterCase: MixedCases
{{- end -}}

{{/*
System accounts for replication (root only; replication uses root credentials)
*/}}
{{- define "mariadb.replication.spec.systemAccounts" -}}
systemAccounts:
  - name: root
    initAccount: true
    passwordGenerationPolicy:
      length: 10
      numDigits: 3
      numSymbols: 4
      letterCase: MixedCases
{{- end -}}

{{/*
System accounts for galera (root only; numSymbols=0 to avoid comment-char bug in wsrep_sst_auth option file)
*/}}
{{- define "mariadb.galera.spec.systemAccounts" -}}
systemAccounts:
  - name: root
    initAccount: true
    passwordConfig:
      length: 10
      numDigits: 3
      numSymbols: 0
      letterCase: MixedCases
{{- end -}}

{{/*
System accounts for replication topology (Phase A account-model RFC; design review issue 3 from 2026-05-31 audit).

Phase A scope is DECLARATIVE ONLY. kb_internal_root and kb_replicator are declared as KubeBlocks-managed systemAccounts with `initAccount: true` so KB controller materializes a placeholder Secret per account and tracks the lifecycle hook, but does NOT execute `accountProvision.statement.create` SQL against the engine. Per `transformer_component_account_provision.go:161-167`, `initAccount: true` short-circuits the provision exec path.

DB-side runtime behavior is still owned by chart scripts: chart's `ensure_internal_local_admin` (cmpd-replication.yaml) and initdb (cmpd.yaml) continue to inline-create + maintain kb_internal_root and kb_replicator using `${MARIADB_ROOT_PASSWORD}`. The `kb_internal_root` @'%' allowlist is intentionally narrow: backup-required RELOAD/PROCESS, replication monitor/admin grants needed by syncer and mariabackup, narrow kubeblocks table grants, and SELECT mysql.user. `kb_replicator` remains REPLICATION SLAVE only.

Phase A's only behavior delta is that KB controller now materializes a Secret per declared account and tracks `Component.status.conditions[SystemAccountProvision]`. The KB-managed Secret password is random (per passwordConfig below) and INTENTIONALLY DIFFERENT from the DB-side password (= MARIADB_ROOT_PASSWORD). No external consumer reads these two Secrets in Phase A; alpha.110 also did not expose them.

Phase B (separate future PR) will switch the chart to source the kb_internal_root / kb_replicator password from these Secrets via `credentialVarRef`, define `statement.create` + `statement.update` for real KB-driven provision, and sweep all 16+ script call sites in `ensure_internal_local_admin`, `replication-roleprobe.sh`, and `replication-switchover.sh` to use `${KB_INTERNAL_ROOT_PASSWORD}` / `${KB_REPLICATOR_PASSWORD}` atomically. Phase B's full grant contract design is captured in the addon-side RFC catalog.
*/}}
{{- define "mariadb.semisync.spec.systemAccounts" -}}
systemAccounts:
  - name: root
    initAccount: true
    passwordConfig:
      length: 10
      numDigits: 3
      numSymbols: 4
      letterCase: MixedCases
  - name: kb_internal_root
    initAccount: true
    passwordConfig:
      length: 32
      numDigits: 8
      numSymbols: 0
      letterCase: MixedCases
  - name: kb_replicator
    initAccount: true
    passwordConfig:
      length: 32
      numDigits: 8
      numSymbols: 0
      letterCase: MixedCases
{{- end -}}

{{/*
System accounts for standalone topology (Phase A account-model RFC). Same declarative-only scope as the semisync helper above. Standalone declares only kb_internal_root because there is no replication (single-node).
*/}}
{{- define "mariadb.standalone.spec.systemAccounts" -}}
systemAccounts:
  - name: root
    initAccount: true
    passwordConfig:
      length: 10
      numDigits: 3
      numSymbols: 4
      letterCase: MixedCases
  - name: kb_internal_root
    initAccount: true
    passwordConfig:
      length: 32
      numDigits: 8
      numSymbols: 0
      letterCase: MixedCases
{{- end -}}

{{/*
Common vars for replication and galera
*/}}
{{- define "mariadb.spec.vars" -}}
vars:
  - name: MARIADB_ROOT_USER
    valueFrom:
      credentialVarRef:
        name: root
        optional: false
        username: Required
  - name: MARIADB_ROOT_PASSWORD
    valueFrom:
      credentialVarRef:
        name: root
        optional: false
        password: Required
  - name: CLUSTER_NAME
    valueFrom:
      clusterVarRef:
        clusterName: Required
  - name: CLUSTER_NAMESPACE
    valueFrom:
      clusterVarRef:
        namespace: Required
  - name: CLUSTER_UID
    valueFrom:
      clusterVarRef:
        clusterUID: Required
  - name: COMPONENT_NAME
    valueFrom:
      componentVarRef:
        optional: false
        shortName: Required
  - name: COMPONENT_POD_LIST
    valueFrom:
      componentVarRef:
        optional: false
        podNames: Required
  - name: COMPONENT_REPLICAS
    valueFrom:
      componentVarRef:
        optional: false
        replicas: Required
  - name: SERVICE_ETCD_ENDPOINT
    valueFrom:
      serviceRefVarRef:
        name: etcd
        endpoint: Required
        optional: true
  - name: LOCAL_ETCD_POD_FQDN
    valueFrom:
      componentVarRef:
        compDef: {{ .Values.etcd.etcdCmpdName }}
        optional: true
        podFQDNs: Required
  - name: LOCAL_ETCD_PORT
    valueFrom:
      serviceVarRef:
        compDef: {{ .Values.etcd.etcdCmpdName }}
        name: headless
        optional: true
        port:
          name: client
          option: Optional
  - name: SYNCER_HTTP_PORT
    value: "3601"
{{- end -}}

{{/*
Exporter container
*/}}
{{- define "mariadb.container.exporter" -}}
- name: exporter
  imagePullPolicy: {{ default "IfNotPresent" .Values.image.prom.pullPolicy }}
  ports:
    - name: metrics
      containerPort: 9104
      protocol: TCP
  env:
    - name: DATA_SOURCE_NAME
      value: "$(MARIADB_ROOT_USER):$(MARIADB_ROOT_PASSWORD)@(localhost:3306)/"
{{- end -}}

{{- define "mariadb.container.readinessProbe" -}}
readinessProbe:
  exec:
    command:
      - /bin/sh
      - -c
      - |
        cat /proc/net/tcp /proc/net/tcp6 2>/dev/null |
          awk '$4 == "0A" && $2 ~ /:0CEA$/ { found = 1; exit 0 } END { exit !found }'
  initialDelaySeconds: 5
  periodSeconds: 5
  timeoutSeconds: 2
  successThreshold: 1
  failureThreshold: 3
{{- end -}}
