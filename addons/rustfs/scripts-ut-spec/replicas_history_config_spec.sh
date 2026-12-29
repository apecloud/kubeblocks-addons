# shellcheck shell=sh

Describe "RustFS replicas history ConfigMap contract"
  setup_case() {
    case_dir=$(mktemp -d -t rustfs-replicas-history-XXXXXX) || return $?
    mock_bin="${case_dir}/bin"
    call_log="${case_dir}/kubectl.calls"
    create_manifest="${case_dir}/create-manifest.yaml"
    history_dir="${case_dir}/history"
    history_file="${history_dir}/RUSTFS_REPLICAS_HISTORY"
    mkdir -p "${mock_bin}" "${history_dir}" || return $?
    : >"${call_log}" || return $?

    cat >"${mock_bin}/kubectl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"${KUBECTL_CALL_LOG}"

case "$*" in
  "get configmaps rustfs-rustfs-configuration -n test --ignore-not-found -o name")
    get_count_file="${KUBECTL_GET_COUNT_FILE}"
    get_count=$(cat "${get_count_file}")
    get_count=$((get_count + 1))
    printf '%s\n' "${get_count}" >"${get_count_file}"
    get_mode="${KUBECTL_GET_MODE:-present}"
    if [ "${get_count}" -gt 1 ] && [ -n "${KUBECTL_RECHECK_MODE:-}" ]; then
      get_mode="${KUBECTL_RECHECK_MODE}"
    fi
    case "${get_mode}" in
      present) printf '%s\n' 'configmap/rustfs-rustfs-configuration' ;;
      absent) : ;;
      fail) exit 41 ;;
      *) exit 46 ;;
    esac
    ;;
  "get configmaps rustfs-rustfs-configuration -n test -o jsonpath={.data.RUSTFS_REPLICAS_HISTORY}")
    [ "${KUBECTL_READ_MODE:-success}" = success ] || exit 42
    printf '%s' "${KUBECTL_READ_VALUE-[4]}"
    ;;
  "get configmaps rustfs-rustfs-configuration -n test -o jsonpath={.metadata.resourceVersion}{'\\t'}{.data.RUSTFS_REPLICAS_HISTORY}")
    case "${KUBECTL_READ_MODE:-success}" in
      success)
        case "${KUBECTL_PATCH_MODE:-success}:$(cat "${KUBECTL_RACE_PHASE_FILE}")" in
          retry_invalid:1) printf '2\t[4,7]' ;;
          race:1) printf '2\t[4,12]' ;;
          race:2) printf '3\t[4,12]' ;;
          post_patch_race:1) printf '2\t[4,8,12]' ;;
          post_confirm_race:0) printf '1\t[4]' ;;
          post_confirm_race:1)
            printf '2\n' >"${KUBECTL_RACE_PHASE_FILE}"
            printf '2\t[4,8]'
            ;;
          post_confirm_race:3) printf '3\t[4,8,12]' ;;
          post_confirm_race:4) printf '4\t[4,8,12]' ;;
          fence_fail:*)
            phase=$(cat "${KUBECTL_RACE_PHASE_FILE}")
            resource_version=$((phase + 1))
            if [ "${phase}" -eq 0 ]; then
              printf '%s\t[4]' "${resource_version}"
            else
              printf '%s\t[4,8]' "${resource_version}"
            fi
            ;;
          *)
            if [ -s "${KUBECTL_PATCHED_VALUE_FILE}" ]; then
              case "${KUBECTL_CONFIRM_MODE:-success}" in
                success)
                  printf '2\t'
                  cat "${KUBECTL_PATCHED_VALUE_FILE}"
                  ;;
                fail) exit 42 ;;
                malformed) printf '2' ;;
                stale) printf '2\t[4]' ;;
                *) exit 47 ;;
              esac
            else
              printf '1\t%s' "${KUBECTL_READ_VALUE-[4]}"
            fi
            ;;
        esac
        ;;
      malformed) printf '%s' "${KUBECTL_READ_VALUE-[4]}" ;;
      *) exit 42 ;;
    esac
    ;;
  "create -f -")
    cat >"${KUBECTL_CREATE_MANIFEST}"
    [ "${KUBECTL_CREATE_MODE:-success}" = success ] || exit 43
    ;;
  "patch configmap rustfs-rustfs-configuration -n test --type strategic -p "*)
    case "${KUBECTL_PATCH_MODE:-success}" in
      success)
        printf '%s' "$*" | sed -n 's/.*"RUSTFS_REPLICAS_HISTORY":"\([^"]*\)".*/\1/p' >"${KUBECTL_PATCHED_VALUE_FILE}"
        ;;
      retry_invalid)
        printf '1\n' >"${KUBECTL_RACE_PHASE_FILE}"
        exit 44
        ;;
      race)
        case "$*" in
          *'"resourceVersion":"1"'*)
            printf '1\n' >"${KUBECTL_RACE_PHASE_FILE}"
            exit 44
            ;;
          *'"resourceVersion":"2"'*)
            printf '%s' "$*" | sed -n 's/.*"RUSTFS_REPLICAS_HISTORY":"\([^"]*\)".*/\1/p' >"${KUBECTL_PATCHED_VALUE_FILE}"
            printf '2\n' >"${KUBECTL_RACE_PHASE_FILE}"
            ;;
          *'"resourceVersion":"3"'*) : ;;
          *) : ;;
        esac
        ;;
      post_patch_race)
        printf '%s' "$*" | sed -n 's/.*"RUSTFS_REPLICAS_HISTORY":"\([^"]*\)".*/\1/p' >"${KUBECTL_PATCHED_VALUE_FILE}"
        printf '1\n' >"${KUBECTL_RACE_PHASE_FILE}"
        ;;
      post_confirm_race)
        case "$*" in
          *'"resourceVersion":"1"'*)
            printf '1\n' >"${KUBECTL_RACE_PHASE_FILE}"
            ;;
          *'"resourceVersion":"2"'*)
            printf '3\n' >"${KUBECTL_RACE_PHASE_FILE}"
            exit 44
            ;;
          *'"resourceVersion":"3"'*)
            printf '4\n' >"${KUBECTL_RACE_PHASE_FILE}"
            ;;
          *'"resourceVersion":"4"'*) : ;;
          *) exit 48 ;;
        esac
        ;;
      fence_fail)
        resource_version=$(printf '%s' "$*" | sed -n 's/.*"resourceVersion":"\([0-9]*\)".*/\1/p')
        printf '%s\n' "${resource_version}" >"${KUBECTL_RACE_PHASE_FILE}"
        case "${resource_version}" in
          1|3|5|7|9) : ;;
          2|4|6|8|10) exit 44 ;;
          *) exit 49 ;;
        esac
        ;;
      *) exit 44 ;;
    esac
    ;;
  *)
    printf 'unexpected kubectl call: %s\n' "$*" >&2
    exit 45
    ;;
esac
EOF
    chmod +x "${mock_bin}/kubectl" || return $?

    sed \
      -e "s|replicas_history_file=\"/rustfs-config/RUSTFS_REPLICAS_HISTORY\"|replicas_history_file=\"${history_file}\"|" \
      -e 's/namespace={{ .CLUSTER_NAMESPACE }}/namespace=test/' \
      -e 's/name={{ .RUSTFS_COMPONENT_NAME }}-rustfs-configuration/name=rustfs-rustfs-configuration/' \
      -e 's/{{ .CLUSTER_NAMESPACE }}/test/g' \
      -e 's/{{ .RUSTFS_COMPONENT_NAME }}/rustfs/g' \
      -e 's/{{ .CLUSTER_NAME }}/rustfs/g' \
      -e 's/{{ .CLUSTER_COMPONENT_NAME }}/rustfs/g' \
      "${SHELLSPEC_CWD}/addons/rustfs/scripts/replicas-history-config.sh" \
      >"${case_dir}/replicas-history-config.sh" || return $?
    chmod +x "${case_dir}/replicas-history-config.sh" || return $?

    export PATH="${mock_bin}:${PATH}"
    export KUBECTL_CALL_LOG="${call_log}"
    export KUBECTL_CREATE_MANIFEST="${create_manifest}"
    export KUBECTL_GET_COUNT_FILE="${case_dir}/kubectl.get-count"
    printf '0\n' >"${KUBECTL_GET_COUNT_FILE}" || return $?
    export KUBECTL_RACE_PHASE_FILE="${case_dir}/kubectl.race-phase"
    printf '0\n' >"${KUBECTL_RACE_PHASE_FILE}" || return $?
    export KUBECTL_PATCHED_VALUE_FILE="${case_dir}/kubectl.patched-value"
    : >"${KUBECTL_PATCHED_VALUE_FILE}" || return $?
    export RUSTFS_COMP_REPLICAS=8 SERVICE_VERSION=1.1.0 POD_NAME=rustfs-0
    cp "${SHELLSPEC_CWD}/addons/rustfs/scripts/pool-validation.sh" "${case_dir}/" || return $?
    sed "s|/rustfs-config/RUSTFS_REPLICAS_HISTORY|${history_file}|" \
      "${SHELLSPEC_CWD}/addons/rustfs/scripts/startup.sh" >"${case_dir}/startup.sh" || return $?
    cat >"${mock_bin}/hostname" <<'EOF'
#!/bin/sh
echo "$POD_NAME"
EOF
    printf '%s\n' '#!/bin/sh' 'exit 0' >"${mock_bin}/getent"
    chmod +x "${mock_bin}/hostname" "${mock_bin}/getent"
  }

  cleanup_case() {
    rm -rf "${case_dir}"
  }

  run_case() {
    KUBECTL_GET_MODE="${1:-present}" \
      KUBECTL_READ_MODE="${2:-success}" \
      KUBECTL_CREATE_MODE="${3:-success}" \
      KUBECTL_PATCH_MODE="${4:-success}" \
      KUBECTL_RECHECK_MODE="${5:-}" \
      KUBECTL_READ_VALUE="${6-[4]}" \
      KUBECTL_CONFIRM_MODE="${7:-success}" \
      "${SHELLSPEC_SHELL}" "${case_dir}/replicas-history-config.sh"
  }

  patch_count() {
    grep -c '^patch configmap' "$call_log" || :
  }

  BeforeEach 'setup_case'
  AfterEach 'cleanup_case'

  Context "supported expansions"
    Parameters
      1.0.7 8
      1.1.0 8
      1.0.7 12
      1.1.0 12
      1.0.7 6
      1.0.7 7
      1.0.7 10
    End
    It "commits and confirms 4 to $2 on $1"
      export SERVICE_VERSION="$1" RUSTFS_COMP_REPLICAS="$2"
      When call run_case
      The status should be success
      The output should include "updated successfully"
      The contents of file "$KUBECTL_PATCHED_VALUE_FILE" should eq "[4,$2]"
      The contents of file "$history_file" should eq "[4,$2]"
      The result of function patch_count should eq 2
    End
  End

  Context "rejected expansions"
    Parameters
      1.0.7 EC:2 6 0 '[4]'
      1.0.7 EC:2 6 4 '[4,6]'
      1.1.0 EC:2 6 3 '[4]'
      1.1.0 EC:2 6 5 '[4,6]'
      1.1.0 '' 6 0 '[4]'
      1.1.0 '' 6 4 '[4,6]'
      1.1.0 '' 10 9 '[4,10]'
      1.0.7 EC:0 5 4 '[4,5]'
      1.1.0 EC:0 5 4 '[4,5]'
    End
    It "leaves [4] unpatched and gives pod $4 history $5 on $1 with STANDARD=$2"
      export SERVICE_VERSION="$1" RUSTFS_STORAGE_CLASS_STANDARD="$2" RUSTFS_COMP_REPLICAS="$3" POD_NAME="rustfs-$4"
      When call run_case
      The status should be success
      The stderr should include "FATAL"
      The contents of file "$history_file" should eq "$5"
      The result of function patch_count should eq 0
      The file "$KUBECTL_PATCHED_VALUE_FILE" should be empty file
    End
  End

  Context "new pod startup"
    Parameters
      1.0.7 EC:2 'storage class validation failed for pool 1 (2 drives): Standard storage class parity 2 should be less than or equal to 1'
      1.1.0 EC:2 'storage class validation failed for pool 1 (2 drives): Standard storage class parity 2 should be less than or equal to 1'
      1.1.0 '' 'erasure stripe width mismatch across storage pools'
    End
    It "rejects 4 to 6 before DNS on $1 with STANDARD=$2"
      export SERVICE_VERSION="$1" RUSTFS_STORAGE_CLASS_STANDARD="$2" RUSTFS_COMP_REPLICAS=6 POD_NAME=rustfs-4
      run_case 2>/dev/null || return $?
      When run /bin/sh "$case_dir/startup.sh"
      The status should be failure
      The stderr should include "$3"
      The output should not include "Waiting for all peer DNS"
    End
  End

  expand_with_rrs() {
    unset RUSTFS_STORAGE_CLASS_STANDARD RUSTFS_ERASURE_SET_DRIVE_COUNT
    export SERVICE_VERSION=1.0.7 RUSTFS_STORAGE_CLASS_RRS=EC:2
    export RUSTFS_COMP_REPLICAS=6 POD_NAME=rustfs-4
    run_case 2>/dev/null || return $?
    echo "new pod: $(cat "$history_file"), patches: $(patch_count)"
    if /bin/sh "$case_dir/startup.sh"; then return 1; fi

    POD_NAME=rustfs-0
    run_case 2>/dev/null || return $?
    echo "old pod: $(cat "$history_file"), patches: $(patch_count)"

    RUSTFS_COMP_REPLICAS=8 POD_NAME=rustfs-4
    run_case
  }

  patches_to_eight() {
    grep '^patch configmap' "$call_log" | grep -Fc '"RUSTFS_REPLICAS_HISTORY":"[4,8]"' || :
  }

  It "rejects 4 to 6 before DNS with RRS=EC:2 and then commits 4 to 8"
    When call expand_with_rrs
    The status should be success
    The output should include "new pod: [4,6], patches: 0"
    The stderr should include "storage class validation failed for pool 1 (2 drives): Reduced redundancy storage class parity 2 should be less than or equal to 1"
    The output should not include "Waiting for all peer DNS"
    The output should include "old pod: [4], patches: 0"
    The result of function patch_count should eq 2
    The contents of file "$KUBECTL_PATCHED_VALUE_FILE" should eq "[4,8]"
    The contents of file "$history_file" should eq "[4,8]"
    The result of function patches_to_eight should eq 2
  End

  It "revalidates the candidate after a conflict changes the last pool size"
    export SERVICE_VERSION=1.0.7 POD_NAME=rustfs-7
    When call run_case present success success retry_invalid
    The status should be success
    The stderr should include "single-drive"
    The result of function patch_count should eq 1
    The contents of file "$history_file" should eq "[4,7,8]"
  End

  Context "standalone clusters"
    Parameters
      1.0.7
      1.1.0
    End
    It "rejects expansion from one drive on $1"
      export SERVICE_VERSION="$1" RUSTFS_COMP_REPLICAS=5 RUSTFS_STORAGE_CLASS_STANDARD=EC:0
      When call run_case present success success success '' '[1]'
      The status should be success
      The stderr should include "single-drive"
      The contents of file "$history_file" should eq "[1]"
      The result of function patch_count should eq 0
    End
  End

  It "leaves the history key absent for an invalid first pool"
    export RUSTFS_COMP_REPLICAS=17
    When call run_case absent success success success '' ''
    The status should be success
    The stderr should include "not divisible"
    The contents of file "$history_file" should eq "[17]"
    The contents of file "$call_log" should not include "patch configmap"
  End

  Context "invalid pod ordinals"
    Parameters
      rustfs-unknown
      rustfs-99999999999999999999999999
      4
    End
    It "fails without patching when the pod ordinal cannot be read from $1"
      export RUSTFS_COMP_REPLICAS=6 POD_NAME="$1"
      When call run_case
      The status should be failure
      The stderr should include "ordinal"
      The contents of file "$call_log" should not include "patch configmap"
      The path "$history_file" should not be exist
    End
  End

  It "fails when the rejected candidate cannot be written locally"
    export RUSTFS_COMP_REPLICAS=6 POD_NAME=rustfs-4
    rm -rf "$history_dir"
    When call run_case
    The status should be failure
    The stderr should include "Failed to write RUSTFS_REPLICAS_HISTORY"
    The contents of file "$call_log" should not include "patch configmap"
  End

  It "fails before patching without a service version"
    unset SERVICE_VERSION
    When call run_case
    The status should be failure
    The stderr should include "SERVICE_VERSION"
    The contents of file "$call_log" should not include "patch configmap"
  End

  It "updates ConfigMap history and writes the confirmed value locally"
    When call run_case present success success success
    The status should be success
    The output should include "updated successfully"
    The contents of file "${history_file}" should eq "[4,8]"
    The contents of file "${call_log}" should include 'patch configmap rustfs-rustfs-configuration -n test --type strategic -p {"metadata":{"resourceVersion":"1"},"data":{"RUSTFS_REPLICAS_HISTORY":"[4,8]"}}'
  End

  It "creates a missing ConfigMap and writes the initial history snapshot"
    When call run_case absent success success success '' ''
    The status should be success
    The output should include "updated successfully"
    The contents of file "${history_file}" should eq "[8]"
    The contents of file "${create_manifest}" should include "apiVersion: v1"
    The contents of file "${create_manifest}" should include "kind: ConfigMap"
    The contents of file "${create_manifest}" should include "namespace: test"
    The contents of file "${create_manifest}" should include "name: rustfs-rustfs-configuration"
    The contents of file "${create_manifest}" should include "app.kubernetes.io/managed-by: kubeblocks"
    The contents of file "${create_manifest}" should include "app.kubernetes.io/instance: rustfs"
    The contents of file "${create_manifest}" should include "apps.kubeblocks.io/component-name: rustfs"
  End

  It "replaces the local snapshot when an init container retries"
    run_case present success success success >/dev/null || return $?
    When call run_case present success success success
    The status should be success
    The output should include "updated successfully"
    The contents of file "${history_file}" should eq "[4,8]"
  End

  It "fails closed when ConfigMap data cannot be read"
    When call run_case present fail success success
    The status should be failure
    The stderr should include "Failed to read RUSTFS_REPLICAS_HISTORY"
    The path "${history_file}" should not be exist
  End

  It "fails closed when the ConfigMap snapshot has no resource version"
    When call run_case present malformed success success
    The status should be failure
    The stderr should include "Failed to parse RUSTFS_REPLICAS_HISTORY snapshot"
    The path "${history_file}" should not be exist
  End

  It "fails closed before patching a malformed replicas history"
    When call run_case present success success success '' 'garbage'
    The status should be failure
    The stderr should include "Failed to parse RUSTFS_REPLICAS_HISTORY history"
    The contents of file "${call_log}" should not include "patch configmap"
    The path "${history_file}" should not be exist
  End

  It "fails closed before patching duplicate replicas history"
    When call run_case present success success success '' '[4,4]'
    The status should be failure
    The stderr should include "Failed to parse RUSTFS_REPLICAS_HISTORY history"
    The contents of file "${call_log}" should not include "patch configmap"
    The path "${history_file}" should not be exist
  End

  It "fails closed before patching descending replicas history"
    When call run_case present success success success '' '[8,4]'
    The status should be failure
    The stderr should include "Failed to parse RUSTFS_REPLICAS_HISTORY history"
    The contents of file "${call_log}" should not include "patch configmap"
    The path "${history_file}" should not be exist
  End

  It "fails closed before patching replicas history outside shell integer range"
    When call run_case present success success success '' '[999999999999999999999999999999]'
    The status should be failure
    The stderr should include "Failed to parse RUSTFS_REPLICAS_HISTORY history"
    The contents of file "${call_log}" should not include "patch configmap"
    The path "${history_file}" should not be exist
  End

  It "preserves the largest valid history value when the current replica count is lower"
    When call run_case present success success success '' '[9223372036854775807]'
    The status should be success
    The output should include "RUSTFS_REPLICAS_HISTORY=[9223372036854775807]"
    The stderr should not include "integer expression expected"
    The contents of file "${history_file}" should eq "[9223372036854775807]"
    The contents of file "${call_log}" should include '"RUSTFS_REPLICAS_HISTORY":"[9223372036854775807]"'
  End

  It "fails closed when a missing ConfigMap cannot be created"
    When call run_case absent success fail success
    The status should be failure
    The stderr should include "Failed to create ConfigMap"
    The path "${history_file}" should not be exist
  End

  It "fails closed when the ConfigMap patch is rejected"
    When call run_case present success success fail
    The status should be failure
    The stderr should include "Failed to update RUSTFS_REPLICAS_HISTORY in ConfigMap test/rustfs-rustfs-configuration after 5 attempts."
    The path "${history_file}" should not be exist
  End

  It "fails closed when ConfigMap existence cannot be checked"
    When call run_case fail success success success
    The status should be failure
    The stderr should include "Failed to check ConfigMap"
    The path "${history_file}" should not be exist
  End

  It "fails closed when confirmed ConfigMap history cannot be written locally"
    rm -rf "${history_dir}"
    When call run_case present success success success
    The status should be failure
    The stderr should include "Failed to write RUSTFS_REPLICAS_HISTORY"
    The output should not include "written to the local file"
    The path "${history_file}" should not be exist
  End

  It "continues when another pod creates the missing ConfigMap concurrently"
    When call run_case absent success fail success present
    The status should be success
    The output should include "updated successfully"
    The contents of file "${history_file}" should eq "[4,8]"
  End

  It "preserves a higher concurrent replicas history update"
    When call run_case present success success race
    The status should be success
    The output should include "RUSTFS_REPLICAS_HISTORY=[4,12]"
    The contents of file "${history_file}" should eq "[4,12]"
    The contents of file "${call_log}" should include 'patch configmap rustfs-rustfs-configuration -n test --type strategic -p {"metadata":{"resourceVersion":"2"},"data":{"RUSTFS_REPLICAS_HISTORY":"[4,12]"}}'
  End

  It "writes the confirmed history when another pod advances it after patch success"
    When call run_case present success success post_patch_race
    The status should be success
    The output should include "RUSTFS_REPLICAS_HISTORY=[4,8,12]"
    The contents of file "${history_file}" should eq "[4,8,12]"
  End

  It "retries when another pod advances history after confirmation but before the local write fence"
    When call run_case present success success post_confirm_race
    The status should be success
    The output should include "RUSTFS_REPLICAS_HISTORY=[4,8,12]"
    The contents of file "${history_file}" should eq "[4,8,12]"
    The contents of file "${call_log}" should include '"resourceVersion":"4"'
  End

  It "fails closed when the patched ConfigMap cannot be confirmed"
    When call run_case present success success success '' '[4]' fail
    The status should be failure
    The stderr should include "Failed to read RUSTFS_REPLICAS_HISTORY"
    The path "${history_file}" should not be exist
  End

  It "fails closed when the confirmed ConfigMap snapshot is malformed"
    When call run_case present success success success '' '[4]' malformed
    The status should be failure
    The stderr should include "Failed to parse confirmed RUSTFS_REPLICAS_HISTORY snapshot"
    The path "${history_file}" should not be exist
  End

  It "fails closed when confirmed history does not include the current replicas"
    When call run_case present success success success '' '[4]' stale
    The status should be failure
    The stderr should include "does not contain replicas 8"
    The path "${history_file}" should not be exist
  End

  It "removes an unfenced local history when confirmation conflicts exhaust retries"
    When call run_case present success success fence_fail
    The status should be failure
    The stderr should include "after 5 attempts"
    The path "${history_file}" should not be exist
  End

  It "fails closed when create fails and the ConfigMap remains absent"
    When call run_case absent success fail success absent
    The status should be failure
    The stderr should include "Failed to create ConfigMap"
    The path "${history_file}" should not be exist
  End

  It "fails closed when create fails and existence cannot be rechecked"
    When call run_case absent success fail success fail
    The status should be failure
    The stderr should include "Failed to create ConfigMap"
    The path "${history_file}" should not be exist
  End
End
