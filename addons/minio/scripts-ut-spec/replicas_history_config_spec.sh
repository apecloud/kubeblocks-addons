# shellcheck shell=sh
# ShellSpec invokes hooks indirectly and executes Mock bodies in separate processes.
# shellcheck disable=SC2329,SC2317

Describe "Minio replicas-history-config script tests"
  Include ../scripts/replicas-history-config.sh

  Describe "effective_history()"
    Context "valid history"
      Parameters
        initial '' 4 '4'
        expansion '4' 8 '4,8'
        unchanged '4,8' 8 '4,8'
        scale-in '4,8' 4 '4,8'
        next-pool '4,8' 12 '4,8,12'
        superseded '4' 12 '4,12'
        unsorted '4,8,4' 6 '4,8,4'
      End
      It "computes $1 topology from [$2] and $3 replicas"
        When call effective_history "$2" "$3"
        The output should eq "$4"
      End
    End

    Context "invalid history or target"
      Parameters
        empty-field '2,,4' '6'
        brackets '[2,4]' '6'
        zero '2,4' '0'
      End
      It "rejects $1 without emitting a history"
        When call effective_history "$2" "$3"
        The status should be failure
        The stderr should be present
        The output should be blank
      End
    End
  End

  Describe "replica history initialization"
    prepare_script() {
      script="$SHELLSPEC_TMPBASE/minio-init.sh"
      config_dir="$SHELLSPEC_TMPBASE/minio-config"
      mkdir -p "$config_dir"
      sed -e 's/{{ .CLUSTER_NAMESPACE }}/test/g' \
          -e 's/{{ .MINIO_COMPONENT_NAME }}/demo-minio/g' \
          -e 's/{{ .CLUSTER_NAME }}/demo/g' \
          -e 's/{{ .CLUSTER_COMPONENT_NAME }}/minio/g' \
          -e "s|/minio-config|$config_dir|g" \
          ../scripts/replicas-history-config.sh > "$script"
      chmod +x "$script"
    }
    BeforeAll prepare_script

    setup() {
      export calls="$SHELLSPEC_TMPBASE/minio-calls"
      history_file="$config_dir/MINIO_REPLICAS_HISTORY"
      export rv=17 separator="$SHELLSPEC_LF" conflicts=0 next_history=''
      rm -f "$calls.patched"
      export probe=present create_error='' history='' read_error='' patch_error=''
      export MINIO_COMP_REPLICAS=2
      export MINIO_POD_NAME=demo-minio-0
      if [ -d "$history_file" ]; then rmdir "$history_file"; fi
      : > "$calls"
      echo '[2,4]' > "$history_file"
    }
    BeforeEach setup

    Mock kubectl
      cm=demo-minio-minio-configuration
      case "$*" in
        "get configmaps $cm -n test --ignore-not-found -o name")
          printf 'probe ' >> "$calls"
          case "$probe" in
            present) echo "configmap/$cm" ;;
            missing) exit 0 ;;
            *) echo "$probe" >&2; exit 1 ;;
          esac ;;
        'create -f -')
          printf 'create ' >> "$calls"
          cat > "$calls.manifest"
          if [ -n "$create_error" ]; then echo "$create_error" >&2; exit 1; fi ;;
        "get configmaps $cm -n test -o "'jsonpath={.metadata.resourceVersion}{"\n"}{.data.MINIO_REPLICAS_HISTORY}')
          printf 'read ' >> "$calls"
          if [ -f "$calls.patched" ]; then
            rv=18
            history=$next_history
          fi
          printf '%s%s%s' "$rv" "$separator" "$history"
          if [ -n "$read_error" ]; then echo "$read_error" >&2; exit 1; fi ;;
        "patch configmap $cm -n test --type merge -p "*)
          printf 'patch %s' "$9" >> "$calls"
          if [ "$conflicts" = always ] || { [ "$conflicts" = once ] && [ ! -f "$calls.patched" ]; }; then
            : > "$calls.patched"
            echo 'Error from server (Conflict)' >&2
            exit 1
          fi
          if [ -n "$patch_error" ]; then echo "$patch_error" >&2; exit 1; fi ;;
        *) echo "unexpected kubectl $*" >> "$calls"; exit 1 ;;
      esac
    End

    Context "stale replica count"
      Parameters:value '' '[2]'
      It "rejects Pod 2 without patching or writing a local file for history '$1'"
        history=$1
        unset HOSTNAME
        MINIO_POD_NAME=demo-minio-2
        rm "$history_file"
        When run "$SHELLSPEC_SHELL" -e "$script"
        The status should eq 1
        The stderr should eq 'Pod demo-minio-2 is outside topology [2]'
        The contents of file "$calls" should eq 'probe read '
        The file "$history_file" should not be exist
      End
    End

    Context "legacy init without MINIO_POD_NAME"
      Parameters:value '' '[2]'
      It "rejects an out-of-range HOSTNAME for history '$1'"
        history=$1
        unset MINIO_POD_NAME
        export HOSTNAME=demo-minio-2
        rm "$history_file"
        When run "$SHELLSPEC_SHELL" -e "$script"
        The status should eq 1
        The stderr should eq 'Pod demo-minio-2 is outside topology [2]'
        The contents of file "$calls" should eq 'probe read '
        The file "$history_file" should not be exist
      End
    End

    Context "invalid init Pod name"
      Parameters:value other-minio-1 demo-minio-01
      It "rejects a malformed name '$1' before bootstrap"
        MINIO_POD_NAME=$1
        # shellcheck disable=SC2016
        When run "$SHELLSPEC_SHELL" -c 'unset HOSTNAME; . "$1"' sh "$script"
        The status should eq 1
        The stderr should be present
        The contents of file "$calls" should eq 'probe read '
        The contents of file "$history_file" should eq '[2,4]'
      End
    End

    It "rejects bootstrap when both Pod name sources are missing"
      # Bash can set HOSTNAME at startup, so unset it inside the child shell.
      # shellcheck disable=SC2016
      When run "$SHELLSPEC_SHELL" -c 'unset MINIO_POD_NAME HOSTNAME; . "$1"' sh "$script"
      The status should eq 1
      The stderr should eq 'Expected Pod name demo-minio-<ordinal>, got '
      The contents of file "$calls" should eq 'probe read '
      The contents of file "$history_file" should eq '[2,4]'
    End

    It "rejects an out-of-range MINIO_POD_NAME even with a valid HOSTNAME"
      MINIO_COMP_REPLICAS=4
      MINIO_POD_NAME=demo-minio-9
      export HOSTNAME=demo-minio-1
      When run "$SHELLSPEC_SHELL" "$script"
      The status should eq 1
      The stderr should eq 'Pod demo-minio-9 is outside topology [4]'
      The contents of file "$calls" should eq 'probe read '
      The contents of file "$history_file" should eq '[2,4]'
    End

    Context "first pool"
      Parameters
        first-pod demo-minio-0 ''
        last-pod demo-minio-3 ''
        hostname-fallback '' demo-minio-3
        downward-api-priority demo-minio-1 demo-minio-9
      End
      It "bootstraps four replicas for $1 with MINIO_POD_NAME='$2' and HOSTNAME='$3'"
        MINIO_COMP_REPLICAS=4
        if [ -n "$2" ]; then MINIO_POD_NAME=$2; else unset MINIO_POD_NAME; fi
        export HOSTNAME="$3"
        When run "$SHELLSPEC_SHELL" "$script"
        The status should be success
        The output should include "updated successfully"
        The contents of file "$calls" should eq 'probe read patch {"metadata":{"resourceVersion":"17"},"data":{"MINIO_REPLICAS_HISTORY":"[4]"}}'
        The contents of file "$history_file" should eq '[4]'
      End
    End

    Context "empty history"
      Parameters:value '' '[]'
      It "initializes an existing ConfigMap with a missing key or empty list"
        history=$1
        When run "$SHELLSPEC_SHELL" "$script"
        The status should be success
        The output should include "updated successfully"
        The contents of file "$calls" should eq 'probe read patch {"metadata":{"resourceVersion":"17"},"data":{"MINIO_REPLICAS_HISTORY":"[2]"}}'
        The contents of file "$history_file" should eq '[2]'
      End
    End

    Context "existing history"
      Parameters
        4 '[2,4]'
        2 '[2,4]'
        6 '[2,4,6]'
      End
      It "writes only the local file for $1 replicas"
        history='[2,4]'
        MINIO_COMP_REPLICAS=$1
        When run "$SHELLSPEC_SHELL" "$script"
        The status should be success
        The output should include "written to the local file"
        The contents of file "$calls" should eq 'probe read '
        The contents of file "$history_file" should eq "$2"
      End
    End

    It "creates a missing ConfigMap once under errexit, then reads it"
      probe=missing
      When run "$SHELLSPEC_SHELL" -e "$script"
      The status should be success
      The output should include "updated successfully"
      The contents of file "$calls" should eq 'probe create read patch {"metadata":{"resourceVersion":"17"},"data":{"MINIO_REPLICAS_HISTORY":"[2]"}}'
      The file "$config_dir/bin/kubectl" should be executable
      The contents of file "$calls.manifest" should include 'name: demo-minio-minio-configuration'
      The contents of file "$calls.manifest" should include 'namespace: test'
      The contents of file "$calls.manifest" should include 'app.kubernetes.io/managed-by: kubeblocks'
      The contents of file "$calls.manifest" should include 'app.kubernetes.io/instance: demo'
      The contents of file "$calls.manifest" should include 'apps.kubeblocks.io/component-name: minio'
      The contents of file "$history_file" should eq '[2]'
    End

    It "uses the other Pod's history after an AlreadyExists race under errexit"
      probe=missing
      create_error='Error from server (AlreadyExists): error when creating "STDIN": configmaps "demo-minio-minio-configuration" already exists'
      history='[2,4]'
      MINIO_COMP_REPLICAS=6
      When run "$SHELLSPEC_SHELL" -e "$script"
      The status should be success
      The output should include "written to the local file"
      The contents of file "$calls" should eq 'probe create read '
      The contents of file "$history_file" should eq '[2,4,6]'
    End

    Context "installation failure"
      Mock cp
        echo "copy failed" >&2
        exit 1
      End
      It "stops before touching the ConfigMap if kubectl cannot be copied"
        When run "$SHELLSPEC_SHELL" "$script"
        The status should eq 1
        The stderr should include "copy failed"
        The contents of file "$calls" should be blank
        The contents of file "$history_file" should eq '[2,4]'
      End
    End

    It "uses a concurrent initializer's history without patching again under errexit"
      conflicts=once
      next_history='[2]'
      MINIO_COMP_REPLICAS=4
      When run "$SHELLSPEC_SHELL" -e "$script"
      The status should be success
      The output should include "written to the local file"
      The contents of file "$calls" should eq 'probe read patch {"metadata":{"resourceVersion":"17"},"data":{"MINIO_REPLICAS_HISTORY":"[4]"}}read '
      The contents of file "$history_file" should eq '[2,4]'
    End

    It "validates the final topology again before writing after a bootstrap conflict"
      conflicts=once
      next_history='[2]'
      MINIO_COMP_REPLICAS=4
      MINIO_POD_NAME=demo-minio-3
      rm "$history_file"
      trace_validation() {
        # shellcheck disable=SC2016
        "$SHELLSPEC_SHELL" -ec '
          __SOURCED__=1
          . "$1"
          validate_member_ordinal() {
            [ ! -e "$replicas_history_file" ] || return 1
            echo "$1 [$2]"
          }
          update_configmap_and_sync_to_local_file
        ' sh "$script"
      }
      When run trace_validation
      The status should be success
      The line 1 of output should eq 'demo-minio-3 [4]'
      The line 2 of output should eq 'demo-minio-3 [2,4]'
      The line 3 of output should eq 'demo-minio-3 [2,4]'
      The line 4 of output should include 'written to the local file'
      The contents of file "$history_file" should eq '[2,4]'
    End

    It "retries with the new resourceVersion if history is still empty"
      conflicts=once
      When run "$SHELLSPEC_SHELL" -e "$script"
      The status should be success
      The output should include "updated successfully"
      The contents of file "$calls" should include 'read patch {"metadata":{"resourceVersion":"18"},"data":{"MINIO_REPLICAS_HISTORY":"[2]"}}'
      The contents of file "$history_file" should eq '[2]'
    End

    It "stops after three conflicts and leaves the local file untouched"
      conflicts=always
      When run "$SHELLSPEC_SHELL" -e "$script"
      The status should eq 1
      The stderr should be present
      patch='read patch {"metadata":{"resourceVersion":"18"},"data":{"MINIO_REPLICAS_HISTORY":"[2]"}}'
      first='read patch {"metadata":{"resourceVersion":"17"},"data":{"MINIO_REPLICAS_HISTORY":"[2]"}}'
      The contents of file "$calls" should eq "probe $first$patch$patch"
      The contents of file "$history_file" should eq '[2,4]'
    End

    Context "invalid ConfigMap response"
      Parameters
        missing-version '' "$SHELLSPEC_LF"
        invalid-version '17x' "$SHELLSPEC_LF"
        missing-separator '17' ''
        wrong-separator '17' ':'
        extra-newline '17' "$SHELLSPEC_LF$SHELLSPEC_LF"
      End
      It "rejects $1 even if history is empty"
        rv=$2
        separator=$3
        When run "$SHELLSPEC_SHELL" "$script"
        The status should eq 1
        The stderr should be present
        The contents of file "$calls" should eq 'probe read '
        The contents of file "$history_file" should eq '[2,4]'
      End
    End

    Context "failed probe"
      Parameters
        Forbidden -e
        timeout +e
        InternalError +e
      End
      It "stops before creation on $1"
        probe=$1
        When run "$SHELLSPEC_SHELL" "$2" "$script"
        The status should be failure
        The stderr should include "$probe"
        The contents of file "$calls" should eq 'probe '
        The contents of file "$history_file" should eq '[2,4]'
      End
    End

    It "propagates creation errors other than AlreadyExists"
      probe=missing
      create_error='Error from server (Forbidden): creation denied'
      When run "$SHELLSPEC_SHELL" "$script"
      The status should be failure
      The stderr should include "$create_error"
      The contents of file "$calls" should eq 'probe create '
      The contents of file "$history_file" should eq '[2,4]'
    End

    Context "failed history read"
      Parameters:value '' '[2]'
      It "never patches or writes even if kubectl produced partial output"
        history=$1
        read_error='request timed out'
        When run "$SHELLSPEC_SHELL" "$script"
        The status should be failure
        The stderr should include "$read_error"
        The contents of file "$calls" should eq 'probe read '
        The contents of file "$history_file" should eq '[2,4]'
      End
    End

    Context "invalid target"
      Parameters:value '' 0 -1 +2 02 2x '2,4'
      It "rejects '$1' before contacting the API server"
        MINIO_COMP_REPLICAS=$1
        When run "$SHELLSPEC_SHELL" "$script"
        The status should be failure
        The stderr should be present
        The contents of file "$calls" should be blank
        The contents of file "$history_file" should eq '[2,4]'
      End
    End

    Context "invalid history"
      Parameters
        missing-brackets '2,4'
        nested-brackets '[[2]]'
        empty-first '[,2]'
        empty-middle '[2,,4]'
        empty-last '[2,]'
        zero '[0]'
        negative '[2,-4]'
        nonnumeric '[2,x]'
        leading-zero '[2,04]'
        multiple-lines "[2]${SHELLSPEC_LF}[2,4]"
        trailing-newline "[2]$SHELLSPEC_LF"
      End
      It "rejects $1 before patching"
        history=$2
        When run "$SHELLSPEC_SHELL" "$script"
        The status should be failure
        The stderr should be present
        The contents of file "$calls" should eq 'probe read '
        The contents of file "$history_file" should eq '[2,4]'
      End
    End

    It "does not log success or touch the file when patch fails"
      patch_error='patch denied'
      When run "$SHELLSPEC_SHELL" "$script"
      The status should be failure
      The stderr should include "$patch_error"
      The output should not include "successfully"
      The contents of file "$calls" should eq 'probe read patch {"metadata":{"resourceVersion":"17"},"data":{"MINIO_REPLICAS_HISTORY":"[2]"}}'
      The contents of file "$history_file" should eq '[2,4]'
    End

    It "fails without logging local success if the history path is a directory"
      rm "$history_file"
      mkdir "$history_file"
      When run "$SHELLSPEC_SHELL" "$script"
      The status should be failure
      The stderr should be present
      The output should include "updated successfully"
      The output should not include "written to the local file"
    End

    rerun_init() {
      history='[2]' MINIO_COMP_REPLICAS=4 "$SHELLSPEC_SHELL" -e "$script" || return 1
      history='[2,4]' MINIO_COMP_REPLICAS=6 "$SHELLSPEC_SHELL" -e "$script"
    }

    It "replaces stale lines with just the latest pools on initContainer restart"
      When run rerun_init
      The status should be success
      The output should include "written to the local file"
      The contents of file "$history_file" should eq '[2,4,6]'
    End
  End
End
