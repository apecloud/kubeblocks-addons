# shellcheck shell=sh
# ShellSpec invokes hooks indirectly and executes Mock bodies in separate processes.
# shellcheck disable=SC2329,SC2317

Describe "MinIO memberJoin"
  prepare_scripts() {
    export MINIO_SCRIPTS_DIR="$SHELLSPEC_TMPBASE/join-scripts"
    config_dir="$SHELLSPEC_TMPBASE/join-config"
    script="$MINIO_SCRIPTS_DIR/member-join.sh"
    history_file="$config_dir/MINIO_REPLICAS_HISTORY"
    mkdir -p "$MINIO_SCRIPTS_DIR" "$config_dir/bin"
    for file in replicas-history-config.sh member-join.sh; do
      sed -e 's/{{ .CLUSTER_NAMESPACE }}/test/g' \
          -e 's/{{ .MINIO_COMPONENT_NAME }}/demo-minio/g' \
          -e "s|/minio-config|$config_dir|g" \
          "../scripts/$file" > "$MINIO_SCRIPTS_DIR/$file"
    done
    # Only the binary installed by init is available, with a timeout on every request.
    cat > "$config_dir/bin/kubectl" <<'KUBECTL'
#!/bin/sh
[ "$1" = --request-timeout=10s ] || exit 1
shift
cm=demo-minio-minio-configuration
case "$*" in
  "get configmaps $cm -n test -o "'jsonpath={.metadata.resourceVersion}{"\n"}{.data.MINIO_REPLICAS_HISTORY}')
    printf 'get ' >> "$calls"
    if [ -f "$calls.patched" ]; then
      printf '18\n%s' "$next_history"
    else
      printf '17\n%s' "$history"
    fi
    exit "$get_status" ;;
  "patch configmap $cm -n test --type merge -p "*)
    printf 'patch %s ' "$9" >> "$calls"
    if [ -n "$patch_error" ] && { [ "$repeat_error" = true ] || [ ! -f "$calls.patched" ]; }; then
      : > "$calls.patched"
      echo "$patch_error" >&2
      exit 1
    fi ;;
  *) echo "unexpected kubectl $*" >&2; exit 1 ;;
esac
KUBECTL
    chmod +x "$config_dir/bin/kubectl"
  }
  BeforeAll prepare_scripts

  setup() {
    unset __SOURCED__
    export calls="$SHELLSPEC_TMPBASE/join-calls"
    export history='[4]' next_history='[4]' get_status=0 patch_error='' repeat_error=false
    export mode=online alias_status=0 info_status=0
    export MINIO_ROOT_USER=testuser MINIO_ROOT_PASSWORD=testpass TLS_ENABLED=false MINIO_API_PORT=''
    patch17='patch {"metadata":{"resourceVersion":"17"},"data":{"MINIO_REPLICAS_HISTORY":"[4,8]"}} '
    patch18='patch {"metadata":{"resourceVersion":"18"},"data":{"MINIO_REPLICAS_HISTORY":"[4,8]"}} '
    : > "$calls"
    rm -f "$calls.patched" "$calls.dir"
    echo '[4,8]' > "$history_file"
  }
  BeforeEach setup

  Mock mc
    [ "$1" = --config-dir ] && [ -d "$2" ] || exit 1
    d=$2
    shift 2
    case "$1" in
      alias)
        printf 'alias ' >> "$calls"
        echo "$d" > "$calls.dir"
        echo "$*" > "$calls.alias"
        exit "$alias_status" ;;
      admin)
        printf 'info ' >> "$calls"
        [ "$d" = "$(cat "$calls.dir")" ] || exit 1
        echo "$*" > "$calls.info"
        printf '{\n  "info": {\n\t"mode" : "%s"\r\n  }\n}\n' "$mode"
        exit "$info_status" ;;
      *) exit 1 ;;
    esac
  End

  Context "committed topology"
    Parameters:value '[4,8]' '[4,8,12]'
    It "returns without mc or a patch for $1"
      history=$1
      When run "$SHELLSPEC_SHELL" "$script"
      The status should be success
      The contents of file "$calls" should eq 'get '
    End
  End

  It "runs main after sourcing init, verifies online locally and commits exactly once"
    When run "$SHELLSPEC_SHELL" "$script"
    The status should be success
    The contents of file "$calls" should eq "get alias info $patch17"
    The contents of file "$calls.alias" should eq 'alias set local http://127.0.0.1:9000 testuser testpass'
    The contents of file "$calls.info" should eq 'admin info local --json'
    The directory "$(cat "$calls.dir")" should not be exist
  End

  It "preserves the caller's source guard and skips main when included"
    # shellcheck disable=SC2016
    When run "$SHELLSPEC_SHELL" -c '__SOURCED__=caller; . "$1"; echo "$__SOURCED__"' sh "$script"
    The output should eq caller
    The contents of file "$calls" should be blank
  End

  It "uses HTTPS and disables verification on both TLS calls"
    TLS_ENABLED=true
    MINIO_API_PORT=9100
    When run "$SHELLSPEC_SHELL" "$script"
    The status should be success
    The contents of file "$calls.alias" should eq 'alias set local https://127.0.0.1:9100 testuser testpass --insecure'
    The contents of file "$calls.info" should eq 'admin info local --json --insecure'
    The contents of file "$calls" should eq "get alias info $patch17"
  End

  It "uses a different temporary directory for each invocation and cleans up both"
    run_twice() {
      "$SHELLSPEC_SHELL" "$script" || return 1
      first=$(cat "$calls.dir")
      "$SHELLSPEC_SHELL" "$script" || return 1
      second=$(cat "$calls.dir")
      [ "$first" != "$second" ] && [ ! -d "$first" ] && [ ! -d "$second" ]
    }
    When run run_twice
    The status should be success
  End

  Context "unverified member"
    Parameters
      initializing 0 0 'get alias info '
      online 1 0 'get alias '
      online 0 1 'get alias info '
    End
    It "rejects mode=$1 alias=$2 admin=$3 even with partial online output"
      mode=$1
      alias_status=$2
      info_status=$3
      When run "$SHELLSPEC_SHELL" "$script"
      The status should eq 1
      The stderr should be present
      The stderr should not include "$MINIO_ROOT_PASSWORD"
      The contents of file "$calls" should eq "$4"
      The directory "$(cat "$calls.dir")" should not be exist
    End
  End

  Context "invalid local topology"
    Parameters:value '' '[]' '[04]' '[4,,8]' '4,8' "[4]${SHELLSPEC_LF}[8]" "[4]$SHELLSPEC_LF"
    It "fails before GET"
      printf '%s\n' "$1" > "$history_file"
      When run "$SHELLSPEC_SHELL" "$script"
      The status should eq 1
      The stderr should be present
      The contents of file "$calls" should be blank
    End
  End

  It "fails before GET when the file is missing"
    rm "$history_file"
    When run "$SHELLSPEC_SHELL" "$script"
    The status should eq 1
    The stderr should be present
    The contents of file "$calls" should be blank
  End

  Context "failed or invalid GET"
    Parameters
      partial '[4,8]' 1
      invalid '[4,]' 0
      multiline "[4]$SHELLSPEC_LF" 0
    End
    It "never runs mc or patches on $1 history"
      history=$2
      get_status=$3
      When run "$SHELLSPEC_SHELL" "$script"
      The status should eq 1
      The stderr should be present
      The contents of file "$calls" should eq 'get '
    End
  End

  Context "unrelated or empty history"
    Parameters
      shorter '[4]' '[40]'
      longer '[40]' '[4]'
      divergent '[4,8]' '[4,12]'
      missing '[4,8]' ''
      empty '[4,8]' '[]'
    End
    It "refuses to commit $2 over $3 ($1) even when online"
      printf '%s' "$2" > "$history_file"
      history=$3
      When run "$SHELLSPEC_SHELL" "$script"
      The status should eq 1
      The stderr should be present
      The contents of file "$calls" should eq 'get alias info '
    End
  End

  It "retries a conflict with a fresh resourceVersion without repeating mc"
    patch_error='the object has been modified'
    When run "$SHELLSPEC_SHELL" -e "$script"
    The status should be success
    The contents of file "$calls" should eq "get alias info ${patch17}get $patch18"
  End

  It "accepts a concurrent commit on reread without checking mc again"
    patch_error='Conflict'
    next_history='[4,8,12]'
    When run "$SHELLSPEC_SHELL" "$script"
    The status should be success
    The contents of file "$calls" should eq "get alias info ${patch17}get "
  End

  It "stops when history diverges after a conflict"
    patch_error='Conflict'
    next_history='[4,12]'
    When run "$SHELLSPEC_SHELL" "$script"
    The status should eq 1
    The stderr should be present
    The contents of file "$calls" should eq "get alias info ${patch17}get "
  End

  It "limits repeated conflicts to three attempts"
    patch_error='Conflict'
    repeat_error=true
    When run "$SHELLSPEC_SHELL" "$script"
    The status should eq 1
    The stderr should be present
    The contents of file "$calls" should eq "get alias info ${patch17}get ${patch18}get $patch18"
  End

  It "propagates other patch errors immediately"
    patch_error='Forbidden'
    When run "$SHELLSPEC_SHELL" "$script"
    The status should eq 1
    The stderr should include "$patch_error"
    The contents of file "$calls" should eq "get alias info $patch17"
  End
End
