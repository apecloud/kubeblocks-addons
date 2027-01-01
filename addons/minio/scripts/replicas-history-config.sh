#!/bin/sh

replicas_history_file="/minio-config/MINIO_REPLICAS_HISTORY"

create_cm_if_not_exist() {
  name="$1"
  namespace="$2"

  # Only NotFound produces a successful, empty result.
  existing=$(kubectl get configmaps "$name" -n "$namespace" --ignore-not-found -o name) || return 1
  if [ -n "$existing" ]; then
    return 0
  fi

  if result=$(kubectl create -f - 2>&1 <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  namespace: {{ .CLUSTER_NAMESPACE }}
  name: {{ .MINIO_COMPONENT_NAME }}-minio-configuration
  labels:
    app.kubernetes.io/managed-by: kubeblocks
    app.kubernetes.io/instance: {{ .CLUSTER_NAME }}
    apps.kubeblocks.io/component-name: {{ .CLUSTER_COMPONENT_NAME }}
EOF
  ); then
    return 0
  fi

  # Another Pod may have created it since our probe. Read its history next.
  case "$result" in
    *"Error from server (AlreadyExists):"*) return 0 ;;
    *) printf '%s\n' "$result" >&2; return 1 ;;
  esac
}

validate_replica_count() {
  case "$1" in
    ''|0*|*[!0-9]*) ;;
    *) [ "$1" -gt 0 ] 2>/dev/null && return 0 ;;
  esac
  echo "Invalid MinIO replica count: $1" >&2
  return 1
}

# Validate each entry, including empty fields, without assuming sorted history.
history_max() {
  remaining="$1,"
  max=0
  while [ -n "$remaining" ]; do
    count=${remaining%%,*}
    remaining=${remaining#*,}
    validate_replica_count "$count" || return 1
    if [ "$count" -gt "$max" ]; then
      max=$count
    fi
  done
  printf '%s' "$max"
}

get_cm_key_value() {
  name="$1"
  namespace="$2"
  key="$3"

  # A sentinel keeps command substitution from stripping trailing newlines.
  if ! value=$(kubectl get configmaps "$name" -n "$namespace" -o jsonpath="{.data.$key}" && printf .); then
    echo "Failed to read $key from configmap/$name" >&2
    return 1
  fi
  value=${value%.}
  case "$value" in
    ''|'[]') return 0 ;;
    \[*\]) value=${value#\[}; value=${value%\]} ;;
    *) echo "Invalid $key in configmap/$name" >&2; return 1 ;;
  esac
  history_max "$value" >/dev/null || return 1
  printf '%s' "$value"
}

update_cm_key_value() {
  name="$1"
  namespace="$2"
  key="$3"
  new_value="$4"

  kubectl patch configmap "$name" -n "$namespace" --type strategic -p "{\"data\":{\"$key\":\"$new_value\"}}"
}

get_cm_key_new_value() {
  cur="$1"
  replicas="$2"

  validate_replica_count "$replicas" || return 1
  if [ -z "$cur" ]; then
    printf "[%s]" "$replicas"
  else
    # MinIO only supports scale-out: only append if replicas exceeds current max.
    # Scale-in must not be recorded; doing so generates invalid pool ranges on restart.
    max=$(history_max "$cur") || return 1
    if [ "$replicas" -le "$max" ]; then
      printf "[%s]" "$cur"
    else
      printf "[%s,%s]" "$cur" "$replicas"
    fi
  fi
}

update_configmap_and_sync_to_local_file() {
  namespace="{{ .CLUSTER_NAMESPACE }}"
  name="{{ .MINIO_COMPONENT_NAME }}-minio-configuration"
  key="MINIO_REPLICAS_HISTORY"
  replicas="${MINIO_COMP_REPLICAS:-}"

  validate_replica_count "$replicas" || return 1
  create_cm_if_not_exist "$name" "$namespace" || return 1

  cur=$(get_cm_key_value "$name" "$namespace" "$key") || return 1
  new=$(get_cm_key_new_value "$cur" "$replicas") || return 1

  update_cm_key_value "$name" "$namespace" "$key" "$new" || return 1
  echo "configmap/$name updated successfully with $key=$new"

  if ! printf '%s\n' "$new" > "$replicas_history_file"; then
    echo "Failed to write $replicas_history_file" >&2
    return 1
  fi
  echo "the new value $new has been written to the local file $replicas_history_file"
}

# This is magic for shellspec ut framework.
# Sometime, functions are defined in a single shell script.
# You will want to test it. but you do not want to run the script.
# When included from shellspec, __SOURCED__ variable defined and script
# end here. The script path is assigned to the __SOURCED__ variable.
${__SOURCED__:+false} : || return 0

# main
update_configmap_and_sync_to_local_file
