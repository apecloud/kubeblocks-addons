#!/bin/sh

is_safe_param_name() {
  case "$1" in
    ''|[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_]*|*[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-]*)
      return 1 ;;
  esac
  [ "${#1}" -le 128 ]
}

# Keep the mounted lines as positional arguments. Match whole keys only, without
# interpreting values (which can contain '=', backslashes or credentials).
merge_client_conf() {
  tmp_client_conf=$candidate
  cr=$(printf '\r')
  newline='
'
  overrides=$newline
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%"$cr"}
    case "$line" in
      '#'*|'!'*) continue ;;
      *=*) ;;
      *) continue ;;
    esac
    key=${line%%=*}
    overrides="$overrides$key$newline"
    set -- "$@" "$line"
  done < "$mounted_conf" || return 1

  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%"$cr"}
    key=${line%%=*}
    case "$overrides" in *"$newline$key$newline"*) continue ;; esac
    printf '%s\n' "$line" || return 1
  done < "$base_conf" || return 1
  if [ "$#" -gt 0 ]; then
    printf '%s\n' "$@"
  fi
}

# Only trust a delimited three-digit status after an explicit HTTP marker.
# Ports, log timestamps and Java exception messages can also contain digits.
http_status() {
  for marker in 'HTTP ' 'HTTP/1.0 ' 'HTTP/1.1 ' 'HTTP/2 ' 'Status code: ' 'status code: '; do
    rest=$1
    # Check for the marker before stripping prefixes. Trying every possible
    # prefix of a long Java stack trace is quadratic in some shells.
    while :; do
      case "$rest" in
        *"$marker"*) candidate_code=${rest##*"$marker"} ;;
        *) break ;;
      esac
      case "$candidate_code" in
        [1-5][0-9][0-9][0-9]*) ;;
        [1-5][0-9][0-9]*) printf '%.3s' "$candidate_code"; return ;;
      esac
      rest=${rest%"$marker"*}
    done
  done
}

fail() {
  printf '%s%s\n' "${safe_param:+$safe_param: }" "$2" >&3
  diag_sent=1
  exit "$1"
}

on_exit() {
  rc=$?
  set +e
  if [ -n "$tmp_client_conf" ]; then
    rm -f "$tmp_client_conf"
  fi
  if [ "$completed" = 0 ] && [ "$diag_sent" = 0 ]; then
    fail 1 'unexpected internal error during parameter update'
  fi
  exit "$rc"
}

classify_failure() {
  action="pulsar-admin $subcmd"
  unknown="$action failed (outcome unknown)"
  case "$admin_rc" in
    126|127) fail 1 'pulsar-admin executable unavailable' ;;
  esac
  [ "$admin_rc" -lt 128 ] || fail 1 "$action interrupted by signal"

  # Transport and client failures take precedence over any nested REST text.
  case "$admin_out" in
    *'Error connecting to:'*|*ConnectException*|*'Connection refused'*|*'Connection reset'*|\
    *TimeoutException*|*'timed out'*|*'Request Timeout'*|*UnknownHostException*|\
    *'No route to host'*|*'Network is unreachable'*|*SSLException*|*SSLHandshakeException*|\
    *'PKIX path'*|*OpenSslEngine*)
      fail 1 "cannot reach Pulsar admin endpoint during $subcmd" ;;
    *ClassNotFoundException*|*NoClassDefFoundError*|*FileNotFoundException*|\
    *NoSuchFileException*|*UnsupportedAuthPluginException*)
      fail 1 "$unknown" ;;
  esac

  code=$(http_status "$admin_out")
  case "$code" in
    '') ;;
    2??) fail 1 "$unknown" ;;
    408|409|429) fail 1 "$action failed with HTTP $code" ;;
    4??) fail 112 "$action rejected with HTTP $code" ;;
    *) fail 1 "$action failed with HTTP $code" ;;
  esac

  case "$admin_out" in
    *'non-dynamic configuration'*|*'not a dynamic configuration'*|*"isn't dynamic"*)
      fail 112 "$action rejected non-dynamic parameter" ;;
    *'Invalid dynamic-config value'*) fail 112 "$action rejected invalid value" ;;
    *'PulsarAdminException$PreconditionFailedException'*) fail 112 "$action rejected with HTTP 412" ;;
    *'PulsarAdminException$BadRequestException'*) fail 112 "$action rejected with HTTP 400" ;;
    *'PulsarAdminException$NotFoundException'*) fail 112 "$action rejected with HTTP 404" ;;
    *'PulsarAdminException$NotAuthorizedException'*|*'Unauthorized to validate'*|\
    *'requires super-user access'*|*'Authentication required'*|\
    *'Authorization is not enabled'*|*"Don't have permission"*)
      fail 112 "$action rejected (unauthorized)" ;;
    *) fail 1 "$unknown" ;;
  esac
}

reconfigure_broker() (
  set -eu
  exec 3>&2 2>/dev/null 1>/dev/null
  completed=0
  diag_sent=0
  safe_param=''
  tmp_client_conf=''
  trap on_exit EXIT

  [ -n "${1:-}" ] || fail 112 'missing parameter name'
  LC_ALL=C is_safe_param_name "$1" || fail 112 'invalid parameter name'
  safe_param=$1
  [ "$#" -le 2 ] || fail 112 'expected a parameter name and an optional value'
  case "${PULSAR_BROKER_MAJOR:-}" in
    2|3|4) ;;
    *) fail 1 'invalid Pulsar broker version configuration' ;;
  esac

  if [ "$#" -eq 1 ]; then
    # Earlier brokers remove the metadata but keep the in-memory override.
    [ "$PULSAR_BROKER_MAJOR" = 4 ] ||
      fail 112 "dynamic config removal is unsupported on Pulsar $PULSAR_BROKER_MAJOR.x"
    subcmd=delete-dynamic-config
    set -- --config "$1"
  else
    subcmd=update-dynamic-config
    set -- --config "$1" --value "$2"
  fi

  unavailable='pulsar-admin executable unavailable'
  if [ -n "${PULSAR_HOME:-}" ]; then
    CDPATH='' cd "$PULSAR_HOME" || fail 1 "$unavailable"
  else
    cd /pulsar || cd /opt/pulsar || fail 1 "$unavailable"
  fi
  [ -f bin/pulsar-admin ] && [ -x bin/pulsar-admin ] || fail 1 "$unavailable"

  # kbagent shares the broker mounts, but not its writable image layer.
  unavailable='Pulsar client.conf unavailable'
  base_conf="$(pwd)/conf/client.conf"
  mounted_conf=${PULSAR_MOUNTED_CLIENT_CONF:-/opt/pulsar/conf/client.conf}
  [ -f "$base_conf" ] && [ -r "$base_conf" ] || fail 1 "$unavailable"
  client_conf=$base_conf
  if [ -e "$mounted_conf" ] && ! [ "$mounted_conf" -ef "$base_conf" ]; then
    [ -f "$mounted_conf" ] && [ -r "$mounted_conf" ] || fail 1 "$unavailable"
    umask 077
    candidate="${TMPDIR:-/tmp}/kb-pulsar-client.$$.conf"
    # Claim cleanup ownership only after exclusive creation succeeds.
    if [ -e "$candidate" ] || [ -L "$candidate" ]; then
      fail 1 "$unavailable"
    fi
    set -C
    merge_client_conf > "$candidate" || fail 1 "$unavailable"
    set +C
    client_conf=$tmp_client_conf
  fi

  admin_rc=0
  admin_out=$(PULSAR_CLIENT_CONF="$client_conf" bin/pulsar-admin brokers "$subcmd" "$@" 2>&1 3>&-) || admin_rc=$?
  [ "$admin_rc" = 0 ] || classify_failure
  completed=1
  exit 0
)

${__SOURCED__:+false} : || return 0
reconfigure_broker "$@"
