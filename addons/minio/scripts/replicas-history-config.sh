#!/bin/sh

replicas_history_file="/minio-config/MINIO_REPLICAS_HISTORY"

component="{{ .MINIO_COMPONENT_NAME }}"
name="${component}-minio-configuration"
namespace="{{ .CLUSTER_NAMESPACE }}"
key="MINIO_REPLICAS_HISTORY"
newline='
'

install_kubectl() {
  mkdir -p /minio-config/bin || return 1
  src=$(command -v kubectl) || return 1
  cp "$src" /minio-config/bin/kubectl || return 1
  chmod 0755 /minio-config/bin/kubectl || return 1
}

create_cm_if_not_exist() {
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

# Use comma-separated entries internally. Only storage uses brackets.
parse_history() {
  case "$1" in
    ''|'[]') return 0 ;;
    \[*\]) value=${1#\[}; value=${value%\]} ;;
    *) echo "Invalid $key format" >&2; return 1 ;;
  esac
  history_max "$value" >/dev/null || return 1
  printf '%s' "$value"
}

# Read a single snapshot into cm_rv and cm_history. The sentinel preserves
# the separator for empty history and any invalid trailing newlines.
get_cm_rv_and_history() {
  if ! snapshot=$(kubectl get configmaps "$name" -n "$namespace" \
    -o 'jsonpath={.metadata.resourceVersion}{"\n"}{.data.MINIO_REPLICAS_HISTORY}' && printf .); then
    echo "Failed to read $key from configmap/$name" >&2
    return 1
  fi
  snapshot=${snapshot%.}
  case "$snapshot" in
    *"$newline"*) cm_rv=${snapshot%%"$newline"*} ;;
    *) echo "Missing history separator in configmap/$name" >&2; return 1 ;;
  esac
  case "$cm_rv" in
    ''|*[!0-9]*) echo "Invalid resourceVersion in configmap/$name" >&2; return 1 ;;
  esac
  cm_history=$(parse_history "${snapshot#*"$newline"}") || return 1
}

# Both arguments have already been validated as numeric fields.
cas_set_history() {
  patch=$(printf '{"metadata":{"resourceVersion":"%s"},"data":{"%s":"[%s]"}}' "$1" "$key" "$2")
  if result=$(kubectl patch configmap "$name" -n "$namespace" --type merge -p "$patch" 2>&1); then
    return 0
  fi
  case "$result" in
    *Conflict*|*"the object has been modified"*) return 2 ;;
    *) printf 'Failed to patch configmap/%s: %s\n' "$name" "$result" >&2; return 1 ;;
  esac
}

effective_history() {
  validate_replica_count "$2" || return 1
  if [ -z "$1" ]; then
    printf '%s' "$2"
    return 0
  fi

  # Never drop a committed pool, even when the requested count decreases.
  max=$(history_max "$1") || return 1
  if [ "$2" -gt "$max" ]; then
    printf '%s,%s' "$1" "$2"
  else
    printf '%s' "$1"
  fi
}

# A stale replica count from envFrom can leave a new Pod outside its local pool list.
validate_member_ordinal() {
  ordinal=${1#"$component-"}
  if [ -z "$component" ] || [ "$ordinal" = "$1" ]; then
    printf 'Expected Pod name %s-<ordinal>, got %s\n' "$component" "$1" >&2
    return 1
  fi
  case "$ordinal" in
    0) ;;
    ''|0*|*[!0-9]*)
      printf 'Invalid ordinal for Pod %s\n' "$1" >&2
      return 1 ;;
  esac
  topology_max=$(history_max "$2") || return 1
  if ! [ "$ordinal" -lt "$topology_max" ] 2>/dev/null; then
    printf 'Pod %s is outside topology [%s]\n' "$1" "$2" >&2
    return 1
  fi
}

update_configmap_and_sync_to_local_file() {
  # Older cmpds lack MINIO_POD_NAME in init. InstanceSet sets the hostname to the Pod name.
  # shellcheck disable=SC3028
  pod_name=${MINIO_POD_NAME:-${HOSTNAME:-}}
  replicas="${MINIO_COMP_REPLICAS:-}"
  validate_replica_count "$replicas" || return 1
  install_kubectl || return 1
  create_cm_if_not_exist || return 1

  # Only bootstrap the first pool here. memberJoin commits later pools.
  for attempt in 1 2 3; do
    get_cm_rv_and_history || return 1
    effective=$(effective_history "$cm_history" "$replicas") || return 1
    validate_member_ordinal "$pod_name" "$effective" || return 1
    [ -z "$cm_history" ] || break

    rc=0
    cas_set_history "$cm_rv" "$replicas" || rc=$?
    if [ "$rc" -eq 0 ]; then
      cm_history=$replicas
      echo "configmap/$name updated successfully with $key=[$replicas]"
      break
    fi
    [ "$rc" -eq 2 ] || return 1
    if [ "$attempt" -eq 3 ]; then
      echo "Conflict initializing $key after three attempts" >&2
      return 1
    fi
  done

  effective=$(effective_history "$cm_history" "$replicas") || return 1
  validate_member_ordinal "$pod_name" "$effective" || return 1
  if ! printf '[%s]\n' "$effective" > "$replicas_history_file"; then
    echo "Failed to write $replicas_history_file" >&2
    return 1
  fi
  echo "[$effective] has been written to the local file $replicas_history_file"
}

# This is magic for shellspec ut framework.
# Sometime, functions are defined in a single shell script.
# You will want to test it. but you do not want to run the script.
# When included from shellspec, __SOURCED__ variable defined and script
# end here. The script path is assigned to the __SOURCED__ variable.
${__SOURCED__:+false} : || return 0

# main
update_configmap_and_sync_to_local_file
