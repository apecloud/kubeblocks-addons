#!/bin/sh

default_parity_count() {
  case "$1" in
    1) echo 0 ;;
    2|3) echo 1 ;;
    4|5) echo 2 ;;
    6|7) echo 3 ;;
    *) echo 4 ;;
  esac
}

parse_nonnegative_decimal() {
  value=$1
  name=$2
  original=$value
  case "$value" in
    +*) value=${value#+} ;;
  esac
  case "$value" in
    ''|*[!0-9]*)
      echo "FATAL: $name must be a non-negative decimal integer, got '$original'." >&2
      return 1
      ;;
  esac

  while [ "${value#0}" != "$value" ]; do
    value=${value#0}
  done
  value=${value:-0}

  if [ "${#value}" -gt 20 ]; then
    echo "FATAL: $name is outside the supported 64-bit unsigned integer range, got '$original'." >&2
    return 1
  fi
  if [ "${#value}" -eq 20 ]; then
    # Only prefixes 10..18 can fit. This also keeps the suffix within signed 64-bit range.
    if [ "${value#1[0-8]}" = "$value" ] || [ "${value#?}" -gt 8446744073709551615 ]; then
      echo "FATAL: $name is outside the supported 64-bit unsigned integer range, got '$original'." >&2
      return 1
    fi
  fi
  echo "$value"
}

configured_set_drive_count() {
  if [ "${RUSTFS_ERASURE_SET_DRIVE_COUNT+x}" != "x" ]; then
    # RustFS uses 0 as the explicit automatic-layout sentinel when unset.
    echo 0
    return 0
  fi
  parse_nonnegative_decimal "$RUSTFS_ERASURE_SET_DRIVE_COUNT" "RUSTFS_ERASURE_SET_DRIVE_COUNT"
}

storage_class_parity() {
  case "$1" in
    '') echo "$3" ;;
    EC:*) parse_nonnegative_decimal "${1#EC:}" "$2 parity" ;;
    *)
      echo "FATAL: $2 has unsupported format '$1'; expected EC:<parity>." >&2
      return 1
      ;;
  esac
}

parity_within_limit() {
  # The maximum set width is 16. Avoid shell arithmetic on large unsigned values.
  case "$1" in
    [0-8]) [ "$1" -le "$2" ] ;;
    *) return 1 ;;
  esac
}

validate_storage_class_parity() {
  set_size=$1
  default_rrs=1
  if [ "$set_size" -eq 1 ]; then default_rrs=0; fi
  standard=$(storage_class_parity "${RUSTFS_STORAGE_CLASS_STANDARD-}" RUSTFS_STORAGE_CLASS_STANDARD "$(default_parity_count "$set_size")") || return 1
  rrs=$(storage_class_parity "${RUSTFS_STORAGE_CLASS_RRS-}" RUSTFS_STORAGE_CLASS_RRS "$default_rrs") || return 1

  max_parity=$((set_size / 2))
  if ! parity_within_limit "$standard" "$max_parity"; then
    reason="Standard storage class parity $standard should be less than or equal to $max_parity"
  elif ! parity_within_limit "$rrs" "$max_parity"; then
    reason="Reduced redundancy storage class parity $rrs should be less than or equal to $max_parity"
  elif [ "$standard" -gt 0 ] && [ "$rrs" -gt 0 ] && [ "$standard" -lt "$rrs" ]; then
    reason="Standard storage class parity $standard should be greater than or equal to Reduced redundancy storage class parity $rrs"
  else
    return 0
  fi
  echo "FATAL: storage class validation failed for pool $2 ($set_size drives): $reason" >&2
  return 1
}

drives_per_set() {
  pool_size=$1
  configured=$(configured_set_drive_count) || return 1

  if [ "$pool_size" -eq 1 ]; then
    echo 1
    return 0
  fi

  case "$configured" in
    0) ;;
    2|3|4|5|6|7|8|9|10|11|12|13|14|15|16)
      if [ $((pool_size % configured)) -ne 0 ]; then
        echo "FATAL: pool has $pool_size drives but RUSTFS_ERASURE_SET_DRIVE_COUNT=$configured is not a supported divisor in [2,16]." >&2
        echo 0
        return 1
      fi
      echo "$configured"
      return 0
      ;;
    *)
      echo "FATAL: pool has $pool_size drives but RUSTFS_ERASURE_SET_DRIVE_COUNT=$configured is not a supported divisor in [2,16]." >&2
      echo 0
      return 1
      ;;
  esac

  if [ "$pool_size" -le 16 ]; then
    echo "$pool_size"
    return 0
  fi
  d=16
  while [ $d -ge 2 ]; do
    if [ $((pool_size % d)) -eq 0 ]; then
      echo "$d"
      return 0
    fi
    d=$((d - 1))
  done
  echo "FATAL: pool has $pool_size drives which is not divisible by any erasure set size in [2,16]." >&2
  echo 0
  return 1
}

validate_service_version() {
  case "${1:-}" in
    1.0.7|1.1.0) return 0 ;;
    *) echo "FATAL: unsupported or missing SERVICE_VERSION '${1:-}'." >&2; return 1 ;;
  esac
}

validate_pool_sizes() (
  replicas=$1
  version=${2:-}
  validate_service_version "$version" || return 1
  case "$replicas" in
    ''|,*|*,|*,,*|*[!0-9,]*) echo "FATAL: invalid replicas history." >&2; return 1 ;;
  esac

  prev=0
  pool_index=0
  IFS=','
  for cur in $replicas; do
    if ! [ "$cur" -gt "$prev" ]; then
      echo "FATAL: replicas history must be strictly increasing." >&2
      return 1
    fi
    pool_size=$((cur - prev))
    if [ "$pool_size" -eq 1 ] && [ "$replicas" != 1 ]; then
      echo "FATAL: single-drive pools are only supported in standalone mode." >&2
      return 1
    fi

    # In 1.1.0 an expansion can add multiple sets of the first pool's width.
    if [ "$version" = 1.1.0 ] && [ "$pool_index" -gt 0 ] && [ $((pool_size % first_width)) -eq 0 ]; then
      set_size=$first_width
    else
      set_size=$(drives_per_set "$pool_size") || return 1
    fi
    validate_storage_class_parity "$set_size" "$pool_index" || return 1
    if [ "$pool_index" -eq 0 ]; then
      first_width=$set_size
    elif [ "$version" = 1.1.0 ] && [ "$set_size" -ne "$first_width" ]; then
      echo "FATAL: erasure stripe width mismatch across storage pools" >&2
      return 1
    fi
    prev=$cur
    pool_index=$((pool_index + 1))
  done
)
