#!/bin/sh

# The dot builtin can leave prefix assignments in the current shell.
saved_sourced=${__SOURCED__-}
was_sourced=${__SOURCED__+yes}
__SOURCED__=1
# shellcheck source-path=SCRIPTDIR
# shellcheck source=replicas-history-config.sh
. "${MINIO_SCRIPTS_DIR:-/scripts}/replicas-history-config.sh"
if [ "$was_sourced" = yes ]; then
  __SOURCED__=$saved_sourced
else
  unset __SOURCED__
fi

# Use the copy on the shared emptyDir for both GET and PATCH.
# Global overrides can cause client-go to skip in-cluster configuration.
kubectl() {
  kubectl_error='kubectl at /minio-config/bin/kubectl is not executable in the action container (a static binary is required)'
  if [ ! -x /minio-config/bin/kubectl ]; then
    echo "$kubectl_error" >&2
    return 1
  fi

  kubectl_rc=0
  /minio-config/bin/kubectl "$@" || kubectl_rc=$?
  case "$kubectl_rc" in
    126|127) echo "$kubectl_error" >&2 ;;
  esac
  return "$kubectl_rc"
}

check_online() (
  d=$(mktemp -d) || return 1
  trap 'rm -rf "$d"' EXIT
  trap 'exit 1' HUP INT TERM

  protocol=http
  set --
  if [ "${TLS_ENABLED:-}" = true ]; then
    protocol=https
    set -- --insecure
  fi
  if ! mc --config-dir "$d" alias set local "$protocol://127.0.0.1:${MINIO_API_PORT:-9000}" \
    "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" "$@" >/dev/null 2>&1; then
    echo "Failed to configure local MinIO alias" >&2
    return 1
  fi
  if ! info=$(mc --config-dir "$d" admin info local --json "$@" 2>/dev/null); then
    echo "Failed to read local MinIO status" >&2
    return 1
  fi
  case "$(printf '%s' "$info" | tr -d ' \t\r\n')" in
    *'"mode":"online"'*) return 0 ;;
    *) echo "Local MinIO is not online" >&2; return 1 ;;
  esac
)

member_join() {
  # init writes one line. Strip at most its final newline before validation.
  raw=$(cat "$replicas_history_file" && printf .) || return 1
  raw=${raw%.}
  effective=$(parse_history "${raw%"$newline"}") || return 1
  if [ -z "$effective" ]; then
    echo "Empty local $key" >&2
    return 1
  fi
  validate_member_ordinal "${KB_JOIN_MEMBER_POD_NAME:-}" "$effective" || return 1

  for attempt in 1 2 3; do
    get_cm_rv_and_history || return 1
    # Compare whole entries, including the delimiter after the last one.
    case "$cm_history," in
      "$effective,"*) return 0 ;;
    esac

    # A conflict only invalidates the ConfigMap snapshot.
    if [ "$attempt" -eq 1 ]; then
      check_online || return 1
    fi
    case "$effective" in
      "$cm_history,"*) ;;
      *) echo "Cannot extend [$cm_history] with [$effective]" >&2; return 1 ;;
    esac

    rc=0
    cas_set_history "$cm_rv" "$effective" || rc=$?
    [ "$rc" -eq 2 ] || return "$rc"
  done
  echo "Conflict committing $key after three attempts" >&2
  return 1
}

${__SOURCED__:+false} : || return 0

member_join
