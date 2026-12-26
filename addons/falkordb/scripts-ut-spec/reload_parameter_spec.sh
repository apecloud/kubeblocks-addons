# shellcheck shell=bash

Describe "FalkorDB reconfigure"
  setup_reload() {
    work=$(mktemp -d)
    export work PATH="$work:$PATH"
    unset REDIS_CLI_TLS_CMD SERVICE_PORT REDIS_DEFAULT_PASSWORD
    export REDISCLI_AUTH=stale-secret CLI_OUT='OK\n' CLI_ERR='' CLI_RC=0
    runner=("$BASH" ../scripts/reload-parameter.sh)
    cat >"$work/redis-cli" <<'STUB'
#!/bin/bash
printf '%s\0' "$@" >>"$work/argv"
printf '%s\n' "${REDISCLI_AUTH-unset}" >>"$work/auth"
printf '%b' "$CLI_OUT"
printf '%b' "$CLI_ERR" >&2
if [[ $CLI_RC == signal ]]; then kill -TERM "$$"; fi
exit "$CLI_RC"
STUB
    chmod +x "$work/redis-cli"
  }
  cleanup_reload() { rm -rf "$work"; }
  BeforeEach 'setup_reload'
  AfterEach 'cleanup_reload'

  # Compare the complete diagnostic, including its final newline. No client text may escape.
  check_result() {
    local expected=$1 message=$2 rc=0
    shift 2
    rm -f "$work/argv" "$work/auth"
    "${runner[@]}" "$@" >"$work/out" 2>"$work/err" || rc=$?
    [[ $rc == "$expected" && ! -s $work/out ]] || return 1
    if (( expected == 0 )); then
      [[ ! -s $work/err ]]
    else
      [[ $(wc -c <"$work/err") -le 200 ]] &&
        printf '%s\n' "$message" | cmp -s - "$work/err"
    fi
  }

  check_set() {
    local key=$1 value=$2 name=$3 setting=$4
    shift 4
    check_result 0 '' "$key" "$value" &&
      printf '%s\0' -e --raw "$@" -p "${SERVICE_PORT:-6379}" CONFIG SET "$name" "$setting" | cmp -s - "$work/argv" &&
      printf '%s\n' "${REDIS_DEFAULT_PASSWORD:-unset}" | cmp -s - "$work/auth"
  }

  check_invalid() {
    local message=$1
    shift
    check_result 112 "$message" "$@" && [[ ! -e $work/argv ]]
  }

  Context "plain keys"
    Parameters
      notify-keyspace-events '' ''
      notify-keyspace-events '""' ''
      save '  60  5 * ? [a]  ' '  60  5 * ? [a]  '
      module.key_1 'value-secret' 'value-secret'
    End
    It "passes $1 as one key and one value without inherited authentication"
      When call check_set "$1" "$2" "$1" "$3"
      The status should be success
    End
  End

  Context "compound keys"
    Parameters:value normal replica pubsub
    It "preserves the $1 client output buffer class"
      When call check_set "client-output-buffer-limit $1" '32mb  8mb 60' client-output-buffer-limit "$1 32mb  8mb 60"
      The status should be success
    End
  End

  It "unsets stale authentication with an empty password"
    export REDIS_DEFAULT_PASSWORD='' CLI_OUT='OK'
    When call check_set hz 10 hz 10
    The status should be success
  End

  It "uses only REDISCLI_AUTH for the password and preserves TLS and port"
    export REDIS_DEFAULT_PASSWORD='password secret *' REDIS_CLI_TLS_CMD='--tls --insecure' SERVICE_PORT=6380
    export CLI_OUT='OK\r\n' CLI_ERR='warning password secret *\n'
    When call check_set hz 10 hz 10 --tls --insecure
    The status should be success
  End

  Context "argument validation"
    Parameters
      'parameter: expected key and optional value'
      'parameter: expected key and optional value' hz value-secret extra-secret
      'hz: online removal is unsupported' hz
      'client-output-buffer-limit normal: online removal is unsupported' 'client-output-buffer-limit normal'
      'parameter: invalid name' ''
      'parameter: invalid name' '-bad'
      'parameter: invalid name' '' value-secret
      'parameter: invalid name' '--help' value-secret
      'parameter: invalid name' '9key' value-secret
      'parameter: invalid name' 'a*b' value-secret
      'parameter: invalid name' 'a?b' value-secret
      'parameter: invalid name' 'a[b]' value-secret
      'parameter: invalid name' 'a b' value-secret
      'parameter: invalid name' 'client-output-buffer-limit other' value-secret
      'parameter: invalid name' $'a\nkey-secret' value-secret
      'parameter: invalid name' $'a\tkey-secret' value-secret
      'parameter: invalid name' 'é' value-secret
      'parameter: invalid name' "$(printf 'x%.0s' {1..129})" value-secret
    End
    It "rejects invalid input or deletion before calling redis-cli ($1)"
      When call check_invalid "$@"
      The status should be success
    End
  End

  check_client() {
    local key='client-output-buffer-limit replica'
    export REDIS_DEFAULT_PASSWORD=password-secret CLI_RC="$1" CLI_OUT="$2" CLI_ERR="$3"
    check_result "$4" "$key: $5" "$key" value-secret &&
      printf '%s\0' -e --raw -p 6379 CONFIG SET client-output-buffer-limit 'replica value-secret' | cmp -s - "$work/argv"
  }

  Context "client results"
    Parameters
      0 'ERR invalid value-secret\n' 'warning password-secret' 112 'CONFIG SET rejected (ERR)'
      0 'NOPERM raw-secret\r\n' '' 112 'CONFIG SET rejected (NOPERM)'
      1 '' 'ERR invalid value-secret\n' 112 'CONFIG SET rejected (ERR)'
      1 '' 'READONLY raw-secret\n' 112 'CONFIG SET rejected (READONLY)'
      1 '' 'BUSY Redis is busy running a script raw-secret\n' 112 'CONFIG SET rejected (BUSY)'
      1 '' 'WRONGPASS password-secret\n' 112 'CONFIG SET rejected (WRONGPASS)'
      1 '' 'NOAUTH' 112 'CONFIG SET rejected (NOAUTH)'
      1 '' 'AUTH failed: WRONGPASS password-secret\nNOAUTH Authentication required.\n' 112 'CONFIG SET rejected (NOAUTH)'
      1 '' 'AUTH failed: WRONGPASS password-secret\nI/O timeout raw-secret\n' 1 'CONFIG SET outcome unknown'
      1 '' 'AUTH failed: WRONGPASS password-secret\nraw-secret\nNOAUTH Authentication required.\n' 1 'CONFIG SET outcome unknown'
      1 '' 'BUSY raw-secret\nOK\n' 1 'CONFIG SET outcome unknown'
      1 '' 'connection refused password-secret' 1 'CONFIG SET outcome unknown'
      1 '' 'I/O timeout raw-secret' 1 'CONFIG SET outcome unknown'
      1 'OK\n' 'ERR raw-secret' 1 'CONFIG SET outcome unknown'
      1 'ERR raw-secret' '' 1 'CONFIG SET outcome unknown'
      2 '' 'ERR raw-secret' 1 'CONFIG SET outcome unknown'
      124 '' 'ERR raw-secret' 1 'CONFIG SET outcome unknown'
      signal '' 'ERR raw-secret' 1 'CONFIG SET outcome unknown'
      0 '' '' 1 'CONFIG SET outcome unknown'
      0 'ERROR raw-secret' '' 1 'CONFIG SET outcome unknown'
      0 'unexpected ERR raw-secret' '' 1 'CONFIG SET outcome unknown'
      0 'ok' '' 1 'CONFIG SET outcome unknown'
      0 'OK ' '' 1 'CONFIG SET outcome unknown'
      0 'OK\n\n' '' 1 'CONFIG SET outcome unknown'
      0 'OK\0' '' 1 'CONFIG SET outcome unknown'
      0 'OK\nraw-secret\n' '' 1 'CONFIG SET outcome unknown'
      0 'ERR raw-secret\nOK\n' '' 1 'CONFIG SET outcome unknown'
    End
    It "maps client status $1 to $4 and sanitizes the response"
      When call check_client "$@"
      The status should be success
    End
  End

  It "hides command startup errors when redis-cli is missing"
    mkdir "$work/bin"
    ln -s "$(command -v mktemp)" "$(command -v rm)" "$work/bin/"
    runner=(/usr/bin/env PATH="$work/bin" "${runner[@]}")
    When call check_result 1 'hz: CONFIG SET outcome unknown' hz value-secret
    The status should be success
  End

  It "sanitizes unexpected setup failures even with the longest allowed name"
    key=$(printf 'x%.0s' {1..128})
    printf '%s\n' '#!/bin/bash' 'echo raw-secret >&2' 'exit 112' >"$work/mktemp"
    chmod +x "$work/mktemp"
    When call check_result 1 "$key: CONFIG SET outcome unknown" "$key" value-secret
    The status should be success
  End

  Describe "rendered reconfigure actions"
    build_dependencies() { helm dependency build .. --skip-refresh >/dev/null; }
    BeforeAll 'build_dependencies'

    check_action() {
      local action
      helm template test .. --show-only "templates/cmpd-$1.yaml" >"$work/rendered" || return 1
      action=$(ruby -ryaml -e '
        exec = YAML.load_file(ARGV[0]).fetch("spec").fetch("configs").first.fetch("reconfigure").fetch("exec")
        abort unless exec["targetPodSelector"] == "All" && exec["container"] == ARGV[1]
        command = exec.fetch("command")
        abort unless command == ["/bin/sh", "-c", command[2], "--"]
        puts command[2]
      ' "$work/rendered" "$1") || return 1
      cp ../scripts/reload-parameter.sh "$work/"
      chmod +x "$work/reload-parameter.sh"
      runner=(/bin/sh -c "${action//\/scripts\//$work/}" --)
      check_invalid 'parameter: expected key and optional value' &&
        check_invalid 'hz: online removal is unsupported' hz &&
        check_invalid 'parameter: expected key and optional value' hz value-secret extra-secret &&
        check_set notify-keyspace-events '' notify-keyspace-events '' &&
        check_set save '60  5' save '60  5'
    }

    Parameters:value falkordb falkordb-cluster
    It "forwards the exact argument list through $1"
      When call check_action "$1"
      The status should be success
    End
  End
End
