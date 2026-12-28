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
    first_digit=${value%"${value#?}"}
    remaining_digits=${value#?}
    if [ "$first_digit" != "1" ] || [ "$remaining_digits" -gt 8446744073709551615 ]; then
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

validate_standard_parity() {
  set_size=$1
  storage_class=${RUSTFS_STORAGE_CLASS_STANDARD-}
  case "$storage_class" in
    '') parity=$(default_parity_count "$set_size") ;;
    EC:*) parity=$(parse_nonnegative_decimal "${storage_class#EC:}" "RUSTFS_STORAGE_CLASS_STANDARD parity") || return 1 ;;
    *)
      echo "FATAL: RUSTFS_STORAGE_CLASS_STANDARD has unsupported format '$storage_class'; expected EC:<parity>." >&2
      return 1
      ;;
  esac

  max_parity=$((set_size / 2))
  # The maximum set width is 16. Avoid shell arithmetic on large unsigned values.
  case "$parity" in
    [0-8]) [ "$parity" -le "$max_parity" ] && return 0 ;;
  esac
  echo "FATAL: storage class validation failed for pool $2 ($3 drives): Standard storage class parity $parity should be less than or equal to $max_parity" >&2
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
    validate_standard_parity "$set_size" "$pool_index" "$pool_size" || return 1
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
