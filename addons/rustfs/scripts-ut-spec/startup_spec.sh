# shellcheck shell=bash
# shellcheck disable=SC2034

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "startup_spec.sh skip cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

Describe "RustFS startup bash script tests"
  unset RUSTFS_STORAGE_CLASS_STANDARD RUSTFS_STORAGE_CLASS_RRS RUSTFS_ERASURE_SET_DRIVE_COUNT
  Include ../scripts/pool-validation.sh
  Include ../scripts/startup.sh

  validate_with_erasure_set_drive_count() {
    export RUSTFS_ERASURE_SET_DRIVE_COUNT="$1"
    validate_pool_sizes "$2" 1.1.0
    status=$?
    unset RUSTFS_ERASURE_SET_DRIVE_COUNT
    return "$status"
  }

  validate_with_standard_storage_class() {
    export RUSTFS_STORAGE_CLASS_STANDARD="$1"
    validate_pool_sizes "$2" "${3:-1.0.7}"
    status=$?
    unset RUSTFS_STORAGE_CLASS_STANDARD
    return "$status"
  }

  Describe "default_parity_count()"
    It "returns 0 for 1 drive"
      When call default_parity_count 1
      The output should equal "0"
    End

    It "returns 1 for 2 drives"
      When call default_parity_count 2
      The output should equal "1"
    End

    It "returns 1 for 3 drives"
      When call default_parity_count 3
      The output should equal "1"
    End

    It "returns 2 for 4 drives"
      When call default_parity_count 4
      The output should equal "2"
    End

    It "returns 2 for 5 drives"
      When call default_parity_count 5
      The output should equal "2"
    End

    It "returns 3 for 6 drives"
      When call default_parity_count 6
      The output should equal "3"
    End

    It "returns 4 for 8 drives"
      When call default_parity_count 8
      The output should equal "4"
    End

    It "returns 4 for 16 drives"
      When call default_parity_count 16
      The output should equal "4"
    End
  End

  Describe "drives_per_set()"
    It "returns pool_size for small pools (4)"
      When call drives_per_set 4
      The output should equal "4"
      The status should be success
    End

    It "returns pool_size for pools up to 16"
      When call drives_per_set 16
      The output should equal "16"
      The status should be success
    End

    It "returns largest factor in [2,16] for 24 drives"
      When call drives_per_set 24
      The output should equal "12"
      The status should be success
    End

    It "returns 5 for 25 drives (25=5x5)"
      When call drives_per_set 25
      The output should equal "5"
      The status should be success
    End

    It "returns 16 for 32 drives"
      When call drives_per_set 32
      The output should equal "16"
      The status should be success
    End

    It "fails for 17 drives (prime, no factor in [2,16])"
      When call drives_per_set 17
      The output should equal "0"
      The status should be failure
      The error should include "not divisible"
    End
  End

  Describe "validate_pool_sizes()"
    Context "valid layouts"
      Parameters
        1.0.7 1
        1.1.0 1
        1.1.0 2
        1.1.0 4
        1.1.0 2,4
        1.1.0 3,6,9
        1.0.7 4,8
        1.1.0 4,8
        1.0.7 4,12
        1.1.0 4,12
        1.0.7 4,6
        1.0.7 4,7
        1.0.7 4,10
        1.0.7 6,8
        1.0.7 25,28
        1.1.0 16,32
      End
      It "accepts $2 on $1"
        When call validate_pool_sizes "$2" "$1"
        The status should be success
      End
    End

    Context "1.1.0 stripe width"
      Parameters
        4,6
        4,7
        4,10
        12,15
      End
      It "rejects unequal widths for $1"
        When call validate_pool_sizes "$1" 1.1.0
        The status should be failure
        The error should include "erasure stripe width mismatch across storage pools"
      End
    End

    Context "STANDARD parity"
      Parameters
        1.0.7
        1.1.0
      End
      It "reports the second pool parity error first on $1"
        When call validate_with_standard_storage_class EC:2 4,6 "$1"
        The status should be failure
        The error should include "storage class validation failed for pool 1 (2 drives): Standard storage class parity 2 should be less than or equal to 1"
        The error should not include "width mismatch"
      End
    End

    Context "valid storage classes"
      Parameters:dynamic
        for version in 1.0.7 1.1.0; do
          %data "$version" 1 '' ''
          %data "$version" 1 '' EC:0
          %data "$version" 4 EC:1 ''
          %data "$version" 4 EC:2 EC:+002
          %data "$version" 4 EC:2 EC:2
          %data "$version" 4 EC:0 EC:2
          %data "$version" 4 EC:2 EC:0
        done
      End
      It "accepts STANDARD=$3 RRS=$4 for $2 drives on $1"
        export RUSTFS_STORAGE_CLASS_STANDARD="$3" RUSTFS_STORAGE_CLASS_RRS="$4"
        When call validate_pool_sizes "$2" "$1"
        The status should be success
      End
    End

    Context "invalid RRS values"
      Parameters:matrix
        1.0.7 1.1.0
        ec:1 EC: EC:-1 'EC: 1' EC:1:2 EC:++1 EC:18446744073709551616 EC:19999999999999999999
      End
      It "rejects RRS=$2 on $1"
        export RUSTFS_STORAGE_CLASS_RRS="$2"
        When call validate_pool_sizes 4 "$1"
        The status should be failure
        The error should include "RUSTFS_STORAGE_CLASS_RRS"
      End
    End

    Context "storage class limits"
      Parameters
        1.0.7
        1.1.0
      End
      It "rejects explicit RRS=EC:1 on a single drive on $1"
        export RUSTFS_STORAGE_CLASS_RRS=EC:1
        When call validate_pool_sizes 1 "$1"
        The status should be failure
        The error should include "Reduced redundancy storage class parity 1 should be less than or equal to 0"
      End

      It "rejects positive STANDARD below RRS on $1"
        export RUSTFS_STORAGE_CLASS_STANDARD=EC:1 RUSTFS_STORAGE_CLASS_RRS=EC:2
        When call validate_pool_sizes 4 "$1"
        The status should be failure
        The error should include "pool 0 (4 drives): Standard storage class parity 1 should be greater than or equal to Reduced redundancy storage class parity 2"
      End

      It "enforces the RRS limit even with zero STANDARD on $1"
        export RUSTFS_STORAGE_CLASS_STANDARD=EC:0 RUSTFS_STORAGE_CLASS_RRS=EC:3
        When call validate_pool_sizes 4 "$1"
        The status should be failure
        The error should include "Reduced redundancy storage class parity 3 should be less than or equal to 2"
      End

      It "checks RRS against the set width within an eight-drive pool on $1"
        export RUSTFS_ERASURE_SET_DRIVE_COUNT=4 RUSTFS_STORAGE_CLASS_RRS=EC:3
        When call validate_pool_sizes 8 "$1"
        The status should be failure
        The error should include "pool 0 (4 drives): Reduced redundancy storage class parity 3 should be less than or equal to 2"
      End
    End

    Context "single-drive pools"
      Parameters
        1.0.7 1,5
        1.1.0 1,5
        1.0.7 4,5
        1.1.0 4,5
      End
      It "rejects $2 even with EC:0 on $1"
        When call validate_with_standard_storage_class EC:0 "$2" "$1"
        The status should be failure
        The error should include "single-drive"
      End
    End

    It "rejects unknown versions"
      When call validate_pool_sizes 4 unknown
      The status should be failure
      The error should include "SERVICE_VERSION"
    End

    It "propagates local history read failures"
      When call read_replicas_history /nonexistent/rustfs-history
      The status should be failure
      The error should include "rustfs-history"
    End

    It "uses the configured erasure set drive count for every pool"
      When call validate_with_erasure_set_drive_count "3" "12,15"
      The status should be success
    End

    It "treats an explicit zero erasure set drive count as automatic layout"
      When call validate_with_erasure_set_drive_count "0" "4,8"
      The status should be success
    End

    It "accepts the leading plus syntax accepted by Rust usize parsing"
      When call validate_with_erasure_set_drive_count "+3" "12,15"
      The status should be success
    End

    It "rejects an erasure set drive count that cannot divide a later pool"
      When call validate_with_erasure_set_drive_count "4" "8,10"
      The status should be failure
      The error should include "RUSTFS_ERASURE_SET_DRIVE_COUNT=4"
    End

    It "accepts a numeric erasure set override in single-node mode where RustFS ignores the layout override"
      When call validate_with_erasure_set_drive_count "4" "1"
      The status should be success
    End

    It "accepts erasure set drive count one after parsing in single-node mode"
      When call validate_with_erasure_set_drive_count "1" "1"
      The status should be success
    End

    It "accepts the largest 64-bit erasure set drive count after parsing in single-node mode"
      When call validate_with_erasure_set_drive_count "18446744073709551615" "1"
      The status should be success
    End

    It "rejects a set drive count outside the 64-bit Rust usize range before the single-node bypass"
      When call validate_with_erasure_set_drive_count "18446744073709551616" "1"
      The status should be failure
      The error should include "outside the supported 64-bit unsigned integer range"
    End

    It "rejects an empty erasure set drive count before single-node startup"
      When call validate_with_erasure_set_drive_count "" "1"
      The status should be failure
      The error should include "must be a non-negative decimal integer"
    End

    It "rejects an unsupported erasure set drive count"
      When call validate_with_erasure_set_drive_count "1" "4"
      The status should be failure
      The error should include "supported divisor in [2,16]"
    End

    It "rejects an oversized erasure set drive count before shell arithmetic"
      When call validate_with_erasure_set_drive_count "18446744073709551615" "4"
      The status should be failure
      The error should include "supported divisor in [2,16]"
    End

    It "uses configured STANDARD parity instead of the default parity"
      When call validate_with_standard_storage_class "EC:1" "4,6"
      The status should be success
    End

    It "accepts zero STANDARD parity"
      When call validate_with_standard_storage_class "EC:0" "4,8"
      The status should be success
    End

    It "accepts STANDARD parity equal to half of the first set"
      When call validate_with_standard_storage_class "EC:2" "4,8"
      The status should be success
    End

    It "accepts STANDARD parity with the Rust usize leading plus syntax"
      When call validate_with_standard_storage_class "EC:+1" "4,6"
      The status should be success
    End

    It "accepts STANDARD parity with leading zeroes"
      When call validate_with_standard_storage_class "EC:01" "4,6"
      The status should be success
    End

    It "treats an empty STANDARD value as default parity"
      When call validate_with_standard_storage_class "" "4,6"
      The status should be success
    End

    It "rejects malformed STANDARD storage class values"
      When call validate_with_standard_storage_class "RS:1" "4,6"
      The status should be failure
      The error should include "RUSTFS_STORAGE_CLASS_STANDARD"
    End

    It "rejects STANDARD parity larger than half of the first set"
      When call validate_with_standard_storage_class "EC:3" "4,8"
      The status should be failure
      The error should include "less than or equal to 2"
    End

    It "rejects STANDARD parity outside the 64-bit Rust usize range before shell arithmetic"
      When call validate_with_standard_storage_class "EC:18446744073709551616" "4,8"
      The status should be failure
      The error should include "outside the supported 64-bit unsigned integer range"
    End
  End
End
