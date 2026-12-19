#!/bin/sh
set -eu

CONFIG_FILE="${CONFIG_FILE:-/etc/conf/valkey.conf}"
DATA_LINK="${DATA_LINK:-/etc/conf/..data}"
RELOAD_PARAM_SCRIPT="${RELOAD_PARAM_SCRIPT:-/scripts/reload-parameter.sh}"
RELOAD_VERIFY_CMD="${RELOAD_VERIFY_CMD:-}"
MAX_WAIT="${MAX_WAIT:-15}"
MTIME_FRESH="${MTIME_FRESH:-10}"
MARKER_FILE="${MARKER_FILE:-/data/reload-config-applied.marker}"
GLOBAL_DEADLINE="${GLOBAL_DEADLINE:-}"

if [ -z "$GLOBAL_DEADLINE" ]; then
  GLOBAL_DEADLINE=$(( $(date +%s) + 50 ))
fi

_trace() { echo "TRACE: $*" >&2; }

_build_marker() {
  _bm_host=$(hostname 2>/dev/null)
  _bm_cksum=$(cksum "$1" 2>/dev/null | cut -d' ' -f1)
  [ -n "$_bm_host" ] && [ -n "$1" ] && [ -n "$_bm_cksum" ] || return 1
  echo "${_bm_host}:${1}:${_bm_cksum}"
}

_write_marker() {
  _wm_val=$(_build_marker "$1") || { _trace "marker build failed"; return 1; }
  if echo "$_wm_val" > "$MARKER_FILE" 2>/dev/null && [ -f "$MARKER_FILE" ]; then
    _trace "wrote marker: ${_wm_val}"
    return 0
  fi
  _trace "marker write failed: ${MARKER_FILE}"
  return 2
}

_verify_file=
_config_get_file=
trap 'rm -f "$_config_get_file" "$_verify_file" 2>/dev/null || true' 0
trap 'exit 1' 1 2 15

_check_deadline() {
  if [ "$(date +%s)" -ge "$GLOBAL_DEADLINE" ]; then
    echo "ERROR: global deadline exceeded" >&2
    exit 1
  fi
}

if [ -n "$RELOAD_VERIFY_CMD" ]; then
  _get_cmd="$RELOAD_VERIFY_CMD"
else
  _port="${SERVICE_PORT:-6379}"
  _get_cmd="timeout 5 valkey-cli --no-auth-warning --raw -h 127.0.0.1 -p $_port"
  [ -n "${VALKEY_DEFAULT_PASSWORD:-}" ] && _get_cmd="$_get_cmd -a $VALKEY_DEFAULT_PASSWORD"
  [ -n "${VALKEY_CLI_TLS_ARGS:-}" ] && _get_cmd="$_get_cmd $VALKEY_CLI_TLS_ARGS"
fi

# Keep both raw lines until validation: command substitution strips trailing
# newlines, including the empty value in a valid "key\n\n" response.
_config_get_file=$(mktemp "${TMPDIR:-/tmp}/reload-config-get.XXXXXX")
_read_config_value() {
  $_get_cmd CONFIG GET "$1" > "$_config_get_file" 2>/dev/null || return 1
  _config_value=$(awk -v key="$1" '
    NR == 1 { returned_key = $0 }
    END {
      if (NR != 2 || returned_key != key) exit 1
      print $0
    }
  ' "$_config_get_file")
}

# ── Phase 1: Pre-check — does file differ from runtime? ──────────────
# Compare config file values against live CONFIG GET.  If any dynamic
# param differs, the file carries unapplied changes and we can safely
# proceed to apply regardless of ConfigMap projection timing.

_needs_apply=false
_has_uncheckable=false
_checked_any=false
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in '#'*|'') continue ;; esac
  key=${line%% *}
  value=${line#* }
  [ -n "$key" ] || continue
  [ "$key" = "$value" ] && continue
  _check_deadline
  if ! _read_config_value "$key"; then
    _trace "pre-check ${key}: uncheckable (CONFIG GET failed or malformed)"
    _has_uncheckable=true
    continue
  fi
  _actual=$_config_value
  _cmp_val="$value"; _cmp_val="${_cmp_val#\"}"; _cmp_val="${_cmp_val%\"}"
  if [ "$_actual" != "$_cmp_val" ]; then
    _trace "pre-check ${key}: diff actual='${_actual}' desired='${_cmp_val}'"
    _needs_apply=true
    _checked_any=true
    break
  else
    _trace "pre-check ${key}: match actual='${_actual}'"
    _checked_any=true
  fi
done < "$CONFIG_FILE"

_trace "pre-check result: _needs_apply=${_needs_apply} _has_uncheckable=${_has_uncheckable} _checked_any=${_checked_any}"

# ── Phase 2: File matches runtime — verify freshness before rc=0 ─────
# If every checkable param already matches runtime, succeed only when we
# can positively confirm the file is post-projection.  Without that
# proof the match may be coincidental (stale old values == running
# values) and we must defer so the controller retries after kubelet
# projects the real update.
#
# Heuristic: ..data symlink mtime.  kubelet atomically swaps this
# symlink on every ConfigMap projection.  A recent mtime is a strong
# (but not perfect) indicator that the mounted file reflects the
# current reconfigure target.  kbagent does not pass a generation or
# action identity, so no local signal can strictly prove "this
# reconfigure's target has been projected" vs "previous reconfigure's
# projection is still recent."  MTIME_FRESH bounds the residual false-
# positive window (back-to-back reconfigurations < MTIME_FRESH apart
# while kubelet has not yet projected the second one).

_marker_deferred=false
if [ "$_needs_apply" = "false" ]; then
  MARKER_OBS_WINDOW="${MARKER_OBS_WINDOW:-5}"
  if [ -f "$MARKER_FILE" ]; then
    _prev_marker=$(cat "$MARKER_FILE" 2>/dev/null)
    if _curr_marker=$(_build_marker "$CONFIG_FILE"); then
      if [ -n "$_prev_marker" ] && [ "$_prev_marker" = "$_curr_marker" ]; then
        _trace "content-hash marker matches — observing ${MARKER_OBS_WINDOW}s for projection"
        _obs_waited=0; _obs_initial=$(cat "$CONFIG_FILE")
        while [ "$_obs_waited" -lt "$MARKER_OBS_WINDOW" ]; do
          _check_deadline; sleep 1; _obs_waited=$((_obs_waited + 1))
          if [ "$(cat "$CONFIG_FILE")" != "$_obs_initial" ]; then
            _trace "projection detected at ${_obs_waited}s — will apply"
            _needs_apply=true; break
          fi
        done
        if [ "$_needs_apply" = "false" ]; then
          _trace "marker matched, no projection within ${MARKER_OBS_WINDOW}s — deferring to content polling"
          _marker_deferred=true
        fi
      else
        _trace "marker mismatch prev='${_prev_marker}' curr='${_curr_marker}' — invalidating"
        rm -f "$MARKER_FILE"
      fi
    else
      _trace "marker check: _build_marker failed, preserving existing marker"
    fi
  else
    _trace "no marker file at ${MARKER_FILE}"
  fi
fi

if [ "$_needs_apply" = "false" ]; then
  if [ "$_marker_deferred" = "false" ] && [ "$_checked_any" = "true" ] && [ -L "$DATA_LINK" ]; then
    _now=$(date +%s)
    _link_mtime=$(stat -c %Y "$DATA_LINK" 2>/dev/null \
                  || stat -f %m "$DATA_LINK" 2>/dev/null || echo 0)
    case "$_link_mtime" in *[!0-9]*) _link_mtime=0 ;; esac
    _link_age=$((_now - _link_mtime))
    if [ "$_link_age" -le "$MTIME_FRESH" ]; then
      _trace "..data age=${_link_age}s <= ${MTIME_FRESH}s — recent projection heuristic, runtime matches"
      if _write_marker "$CONFIG_FILE"; then
        exit 0
      fi
    fi
  fi

  _initial=$(cat "$CONFIG_FILE"); _waited=0
  while [ "$_waited" -lt "$MAX_WAIT" ]; do
    _check_deadline; sleep 1; _waited=$((_waited + 1))
    _current=$(cat "$CONFIG_FILE")
    if [ "$_current" != "$_initial" ]; then
      _needs_apply=true; break
    fi
  done

  if [ "$_needs_apply" = "false" ]; then
    if [ "$_checked_any" = "true" ]; then
      _trace "content stable ${MAX_WAIT}s + runtime verified — accepting as applied"
      if _write_marker "$CONFIG_FILE"; then
        exit 0
      fi
    fi
    echo "ERROR: file matches runtime, freshness unconfirmed after ${MAX_WAIT}s" >&2
    echo "retry-safe: yes" >&2
    exit 1
  fi
fi

# ── Phase 3: Apply parameters ────────────────────────────────────────
_timeouts=0
_verify_file=$(mktemp "${TMPDIR:-/tmp}/reload-verify.XXXXXX")

while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in '#'*|'') continue ;; esac
  key=${line%% *}
  value=${line#* }
  [ -n "$key" ] || continue
  [ "$key" = "$value" ] && continue
  _check_deadline

  _apply_val="$value"; _apply_val="${_apply_val#\"}"; _apply_val="${_apply_val%\"}"
  _rc=0
  timeout 5 "$RELOAD_PARAM_SCRIPT" "$key" "$_apply_val" || _rc=$?
  _trace "apply ${key}: rc=${_rc}"
  case "$_rc" in
    0)
      _check_deadline
      _expected=$_apply_val
      if _read_config_value "$key"; then
        _trace "post-SET ${key}: readback='${_config_value}'"
        # Accept normalized units, but never normalize an empty value to
        # a non-empty value or vice versa.
        if [ -n "$_apply_val" ] && [ -n "$_config_value" ]; then
          _expected=$_config_value
        fi
      fi
      printf '%s %s\n' "$key" "$_expected" >> "$_verify_file"
      _timeouts=0
      ;;
    2) _timeouts=0 ;;
    124)
      _timeouts=$((_timeouts + 1))
      echo "WARN: timeout on ${key}" >&2
      if [ "$_timeouts" -ge 2 ]; then
        echo "ERROR: 2 consecutive timeouts, Valkey likely unresponsive" >&2
        exit 1
      fi
      printf '%s %s\n' "$key" "$_apply_val" >> "$_verify_file"
      ;;
    *)
      exit "$_rc" ;;
  esac
done < "$CONFIG_FILE"

# ── Phase 4: Verify — CONFIG GET read-back ────────────────────────────
_verify_failed=false

if [ -s "$_verify_file" ]; then
  while IFS= read -r entry; do
    _vkey=${entry%% *}
    _vexpected=${entry#* }
    _check_deadline
    if ! _read_config_value "$_vkey"; then
      _trace "verify ${_vkey}: expected='${_vexpected}' → FAIL (CONFIG GET failed or malformed)"
      echo "VERIFY FAIL: ${_vkey}: CONFIG GET returned empty or failed" >&2
      _verify_failed=true
      continue
    fi
    _vactual=$_config_value
    if [ "$_vactual" != "$_vexpected" ]; then
      _trace "verify ${_vkey}: actual='${_vactual}' expected='${_vexpected}' → FAIL"
      echo "VERIFY FAIL: ${_vkey}: runtime='${_vactual}' desired='${_vexpected}'" >&2
      _verify_failed=true
    else
      _trace "verify ${_vkey}: actual='${_vactual}' expected='${_vexpected}' → ok"
    fi
  done < "$_verify_file"
fi

if [ "$_verify_failed" = "true" ]; then
  echo "ERROR: CONFIG GET read-back verification failed" >&2
  exit 1
fi

_write_marker "$CONFIG_FILE" || _trace "Phase 4: marker write failed — apply succeeded, future VScale may need retry"
