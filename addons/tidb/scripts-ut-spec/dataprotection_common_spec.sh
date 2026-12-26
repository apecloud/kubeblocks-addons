# shellcheck shell=bash
# shellcheck disable=SC2034

Describe "dataprotection common script tests"
    Include ../dataprotection/common.sh

    setup() {
        unset PD_ADDRESS
        unset PD_POD_FQDN_LIST
        TOOL_CONFIG="$SHELLSPEC_TMPBASE/datasafed.conf"
    }

    BeforeEach 'setup'

    Describe "getToolConfigValue"
        Parameters
            region ""
            missing ""
            root "bucket"
            secret_access_key "fake key=="
        End
        It "reads only the first exact assignment for $1"
            printf '%s\n' "region = " "other_root = wrong" "root_prefix = wrong" \
                "  root=bucket  " "root = second" "secret_access_key = fake key== " > "$TOOL_CONFIG"
            When call getToolConfigValue "$1"
            The status should be success
            The stdout should equal "$2"
        End
    End

    Describe "urlEncode"
        Parameters
            "ab/C=9-_.~" "ab/C=9-_.~"
            "a+b#c&d%e f" "a%2Bb%23c%26d%25e%20f"
            "中" "%E4%B8%AD"
        End
        It "encodes query parameter bytes in $1"
            When call urlEncode "$1"
            The stdout should equal "$2"
        End
    End

    Describe "BR storage URL"
        base_url="s3://bucket/backup?access-key=fake&secret-access-key=fake/key="

        storage_url() {
            printf '%s\n' "root = bucket" "access_key_id = fake" "secret_access_key = ${5:-fake/key=}" \
                "provider = $1" "region = $2" "endpoint = $3" "${4:-}" > "$TOOL_CONFIG"
            setStorageVar
            buildStorageURL /backup
        }

        It "uses the configured TOS region and virtual hosting even with a # in the secret"
            When call storage_url AWS cn-guangzhou https://tos.example "" "fake#key"
            The variable BR_EXTRA_ARGS should equal ""
            The stdout should equal "s3://bucket/backup?access-key=fake&secret-access-key=fake%23key&region=cn-guangzhou&provider=other&force-path-style=false"
        End

        It "keeps AWS region discovery with an empty endpoint"
            When call storage_url AWS us-west-2 ""
            The variable ENDPOINT should equal ""
            The stdout should equal "$base_url&region=us-west-2&force-path-style=false"
        End

        It "preserves the MinIO URL when region is empty"
            When call storage_url Minio "" http://minio:9000
            The variable REGION should equal ""
            The stdout should equal "$base_url"
        End

        It "uses the configured MinIO region without changing path style"
            When call storage_url Minio us-east-1 http://minio:9000
            The stdout should equal "$base_url&region=us-east-1&provider=other"
        End

        Describe "s3-compatible"
            Parameters
                Other us-east-1 FaLsE "&region=us-east-1&provider=other&force-path-style=false"
                Other us-east-1 true "&region=us-east-1&provider=other"
                Other "" false "&force-path-style=false"
                Other "" true ""
                AWS "" false "&force-path-style=false"
                AWS "" "" ""
            End
            It "honors explicit force_path_style='$3' for $1 with region '$2'"
                When call storage_url "$1" "$2" https://s3.example "  force_path_style = $3"
                The stdout should equal "$base_url$4"
            End
        End

        It "keeps the Alibaba endpoint and provider flag"
            When call storage_url Alibaba "" oss.example
            The variable ENDPOINT should equal "https://oss.example"
            The variable BR_EXTRA_ARGS should equal "--s3.provider alibaba"
            The stdout should equal "$base_url"
        End

        Parameters
            Other ""
            TencentCOS ""
            HuaweiOBS ""
            GCS ""
            HuaweiOBS "force_path_style = false"
        End
        It "leaves $1 unchanged with a region and '$2'"
            When call storage_url "$1" cn-south-1 https://storage.example "$2"
            The stdout should equal "$base_url"
        End
    End

    Describe "ensurePDAddress"
        It "keeps an explicit PD_ADDRESS"
            PD_ADDRESS="tidb-pd.default.svc.cluster.local:2379"
            PD_POD_FQDN_LIST="tidb-pd-0.tidb-pd-headless.default.svc.cluster.local"

            When call ensurePDAddress

            The status should be success
            The variable PD_ADDRESS should equal "tidb-pd.default.svc.cluster.local:2379"
            The stdout should equal ""
        End

        It "derives PD_ADDRESS from PD_POD_FQDN_LIST"
            PD_POD_FQDN_LIST="tidb-pd-0.tidb-pd-headless.default.svc.cluster.local,tidb-pd-1.tidb-pd-headless.default.svc.cluster.local"

            When call ensurePDAddress

            The status should be success
            The variable PD_ADDRESS should equal "tidb-pd-0.tidb-pd-headless.default.svc.cluster.local:2379"
            The stdout should equal "PD_ADDRESS is empty; derived PD_ADDRESS=tidb-pd-0.tidb-pd-headless.default.svc.cluster.local:2379 from PD_POD_FQDN_LIST"
        End

        It "keeps an explicit port from PD_POD_FQDN_LIST"
            PD_POD_FQDN_LIST="tidb-pd-0.tidb-pd-headless.default.svc.cluster.local:2379"

            When call ensurePDAddress

            The status should be success
            The variable PD_ADDRESS should equal "tidb-pd-0.tidb-pd-headless.default.svc.cluster.local:2379"
            The stdout should equal "PD_ADDRESS is empty; derived PD_ADDRESS=tidb-pd-0.tidb-pd-headless.default.svc.cluster.local:2379 from PD_POD_FQDN_LIST"
        End

        It "fails when no PD endpoint source exists"
            When call ensurePDAddress

            The status should be failure
            The stderr should equal "PD_ADDRESS is required but empty; set PD_ADDRESS or PD_POD_FQDN_LIST"
        End
    End
End
