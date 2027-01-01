# shellcheck shell=sh

Describe "Minio replicas-history-config script tests"
  Include ../scripts/replicas-history-config.sh

  Describe "get_cm_key_new_value()"
    It "initializes history when current is empty"
      When call get_cm_key_new_value "" "2"
      The output should eq "[2]"
    End

    It "appends on scale-out (new > current max)"
      When call get_cm_key_new_value "2" "4"
      The output should eq "[2,4]"
    End

    It "does not append on scale-in (new < current max)"
      When call get_cm_key_new_value "2,4" "2"
      The output should eq "[2,4]"
    End

    It "does not append when equal to current max"
      When call get_cm_key_new_value "2,4" "4"
      The output should eq "[2,4]"
    End

    It "does not append when equal to last but less than max"
      When call get_cm_key_new_value "2,4,2" "2"
      The output should eq "[2,4,2]"
    End

    It "appends on further scale-out after scale-in"
      When call get_cm_key_new_value "2,4" "6"
      The output should eq "[2,4,6]"
    End

    It "handles single-element history with no change"
      When call get_cm_key_new_value "2" "2"
      The output should eq "[2]"
    End

    Context "invalid history or target"
      Parameters
        empty-field '2,,4' '6'
        brackets '[2,4]' '6'
        zero '2,4' '0'
      End
      It "rejects $1 without emitting a history"
        When call get_cm_key_new_value "$2" "$3"
        The status should be failure
        The stderr should be present
        The output should be blank
      End
    End
  End

  Describe "replica history initialization"
    prepare_script() {
      script="$SHELLSPEC_TMPBASE/minio-init.sh"
      sed -e 's/{{ .CLUSTER_NAMESPACE }}/test/g' \
          -e 's/{{ .MINIO_COMPONENT_NAME }}/demo-minio/g' \
          -e 's/{{ .CLUSTER_NAME }}/demo/g' \
          -e 's/{{ .CLUSTER_COMPONENT_NAME }}/minio/g' \
          -e "s|/minio-config/MINIO_REPLICAS_HISTORY|\$history_file|g" \
          ../scripts/replicas-history-config.sh > "$script"
      chmod +x "$script"
    }
    BeforeAll prepare_script

    setup() {
      export calls="$SHELLSPEC_TMPBASE/minio-calls"
      export history_file="$SHELLSPEC_TMPBASE/minio-history"
      export probe=present create_error='' history='' read_error='' patch_error=''
      export MINIO_COMP_REPLICAS=2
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
        "get configmaps $cm -n test -o jsonpath={.data.MINIO_REPLICAS_HISTORY}")
          printf 'read ' >> "$calls"
          printf '%s' "$history"
          if [ -n "$read_error" ]; then echo "$read_error" >&2; exit 1; fi ;;
        "patch configmap $cm -n test --type strategic -p "*)
          printf 'patch %s\n' "$9" >> "$calls"
          if [ -n "$patch_error" ]; then echo "$patch_error" >&2; exit 1; fi ;;
        *) echo "unexpected kubectl $*" >> "$calls"; exit 1 ;;
      esac
    End

    Context "empty history"
      Parameters:value '' '[]'
      It "initializes an existing ConfigMap with a missing key or empty list"
        history=$1
        When run /bin/sh "$script"
        The status should be success
        The output should include "updated successfully"
        The contents of file "$calls" should eq 'probe read patch {"data":{"MINIO_REPLICAS_HISTORY":"[2]"}}'
        The contents of file "$history_file" should eq '[2]'
      End
    End

    Context "repeated or smaller target"
      Parameters:value 4 2
      It "retains both pools at $1 replicas"
        history='[2,4]'
        MINIO_COMP_REPLICAS=$1
        When run /bin/sh "$script"
        The status should be success
        The output should include "updated successfully"
        The contents of file "$calls" should eq 'probe read patch {"data":{"MINIO_REPLICAS_HISTORY":"[2,4]"}}'
        The contents of file "$history_file" should eq '[2,4]'
      End
    End

    It "creates a missing ConfigMap once under errexit, then reads it"
      probe=missing
      When run /bin/sh -e "$script"
      The status should be success
      The output should include "updated successfully"
      The contents of file "$calls" should eq 'probe create read patch {"data":{"MINIO_REPLICAS_HISTORY":"[2]"}}'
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
      When run /bin/sh -e "$script"
      The status should be success
      The output should include "updated successfully"
      The contents of file "$calls" should eq 'probe create read patch {"data":{"MINIO_REPLICAS_HISTORY":"[2,4,6]"}}'
      The contents of file "$history_file" should eq '[2,4,6]'
    End

    Context "failed probe"
      Parameters
        Forbidden -e
        timeout +e
        InternalError +e
      End
      It "stops before creation on $1"
        probe=$1
        When run /bin/sh "$2" "$script"
        The status should be failure
        The stderr should include "$probe"
        The contents of file "$calls" should eq 'probe '
        The contents of file "$history_file" should eq '[2,4]'
      End
    End

    It "propagates creation errors other than AlreadyExists"
      probe=missing
      create_error='Error from server (Forbidden): creation denied'
      When run /bin/sh "$script"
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
        When run /bin/sh "$script"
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
        When run /bin/sh "$script"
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
        When run /bin/sh "$script"
        The status should be failure
        The stderr should be present
        The contents of file "$calls" should eq 'probe read '
        The contents of file "$history_file" should eq '[2,4]'
      End
    End

    It "does not log success or touch the file when patch fails"
      patch_error='patch denied'
      When run /bin/sh "$script"
      The status should be failure
      The stderr should include "$patch_error"
      The output should not include "successfully"
      The contents of file "$calls" should eq 'probe read patch {"data":{"MINIO_REPLICAS_HISTORY":"[2]"}}'
      The contents of file "$history_file" should eq '[2,4]'
    End

    It "fails without logging local success if the history path is a directory"
      history_file=$SHELLSPEC_TMPBASE
      When run /bin/sh "$script"
      The status should be failure
      The stderr should be present
      The output should include "updated successfully"
      The output should not include "written to the local file"
    End

    rerun_init() {
      history='[2]' MINIO_COMP_REPLICAS=4 /bin/sh -ce '"$1"' sh "$script" || return 1
      history='[2,4]' MINIO_COMP_REPLICAS=6 /bin/sh -ce '"$1"' sh "$script"
    }

    It "replaces stale lines with just the latest pools on initContainer restart"
      When run rerun_init
      The status should be success
      The output should include "written to the local file"
      The contents of file "$history_file" should eq '[2,4,6]'
    End
  End
End
