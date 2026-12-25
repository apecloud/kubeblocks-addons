# shellcheck shell=bash

Describe "PD online config update"
    key=schedule.leader-schedule-limit
    http=http://127.0.0.1:2379

    setup() {
        dir=$(mktemp -d "$SHELLSPEC_TMPBASE/pd-update.XXXXXX")
        script="$dir/update-pd-config.sh"
        unset KB_ENABLE_TLS_BETWEEN_COMPONENTS
        export PD_ARGS="$dir/args" PD_OUT='Success!' PD_ERR='' PD_STATUS=0
        cp ../scripts/common.sh "$dir/"
        sed -e "s|/scripts/|$dir/|g" -e "s|/pd-ctl|$dir/pd-ctl|g" \
            ../scripts/update-pd-config.sh > "$script"
        cat > "$dir/pd-ctl" <<'STUB'
#!/bin/bash
printf '%s\0' "$@" >> "$PD_ARGS"
printf '%s\n' "$PD_OUT"
printf '%s' "$PD_ERR" >&2
exit "$PD_STATUS"
STUB
        chmod +x "$dir/pd-ctl"
    }
    BeforeEach 'setup'

    check_args() {
        printf '%s\0' "$@" | cmp - "$PD_ARGS"
    }

    Context "without TLS"
        Parameters
            missing 'unset'
            empty ''
            disabled 'false'
        End
        It "[$1] uses HTTP without certificates when TLS is disabled"
            if [[ "$2" != unset ]]; then
                export KB_ENABLE_TLS_BETWEEN_COMPONENTS="$2"
            fi
            When run bash "$script" "$key" 8
            The status should be success
            The output should be blank
            The stderr should be blank
            Assert check_args -u "$http" config set -- "$key" 8
        End
    End

    It "uses HTTPS and the cluster certificates when TLS is enabled"
        export KB_ENABLE_TLS_BETWEEN_COMPONENTS=true
        When run bash "$script" "$key" 8
        The status should be success
        The output should be blank
        The stderr should be blank
        Assert check_args -u https://127.0.0.1:2379 --cacert /etc/pki/cluster-tls/ca.pem \
            --cert /etc/pki/cluster-tls/cert.pem --key /etc/pki/cluster-tls/key.pem config set -- "$key" 8
    End

    Context "explicit PD validation errors"
        label_error='bad label does not match format \"^[a-z]+$\"'
        Parameters
            'config item x not found'
            'config prefix foo not found'
            'cannot update config prefix replication-mode'
            'only support changing log level'
            'need to clean up TTL first for schedule'
            'json: cannot unmarshal number into Go value of type uint64'
            'invalid character x'
            'unexpected end of JSON input'
            'invalid syntax'
            'time: invalid duration bad'
            'invalid size: bad'
            'invalid suffix: bad'
            'tolerant-size-ratio should be non-negative'
            'low-space-ratio should be larger than high-space-ratio'
            'high-space-ratio should be smaller than low-space-ratio'
            'leader-schedule-policy foo is invalid'
            'slow-store-evicting-affected-store-ratio-threshold is not set'
            'disable-raft-learner has already been deprecated'
            'store-balance-rate has already been deprecated'
            'isolation-level must be one of location-labels or empty'
            "$label_error"
            'cannot disable placement rules with TiFlash nodes'
            'cannot update MaxReplicas, rule mismatch'
            'cannot to update replication config, rule mismatch'
            'key-type bad is invalid'
            'server-memory-limit should between 0 and 0.99'
            'server-memory-limit-gc-trigger should between 0 and 1'
            'gc-tuner-threshold should between 0 and 1'
            'log level bad is illegal'
            'input value bad is illegal'
            'invalid replication mode: bad'
            '[keyspace] check-region-split-interval should be positive'
            '[PD:server:ErrConfiguration]invalid value'
            '[PD:placement:ErrRuleContent]invalid count'
        End
        It "reports a definite rejection for $1"
            PD_OUT="Failed to set config: [400] \"$1\""
            When run bash "$script" "$key" 8
            The status should equal 112
            The output should be blank
            The stderr should equal "failed to set PD parameter $key: rejected by PD"
        End
    End

    Context "uncertain ordinary replies"
        Parameters
            put 'Failed to set config: [400] "[PD:etcd:ErrEtcdKVPut]failed"'
            conflict 'Failed to set config: [400] "[PD:etcd:ErrEtcdTxnConflict]failed"'
            bootstrap 'Failed to set config: [400] "[PD:cluster:ErrNotBootstrapped]failed"'
            marshal 'Failed to set config: [400] "[PD:json:ErrJSONMarshal]failed"'
            timeout 'Failed to set config: [400] "etcdserver: request timed out"'
            space 'Failed to set config: [400] "etcdserver: mvcc: database space exceeded"'
            deadline 'Failed to set config: [400] "context deadline exceeded"'
            rpc 'Failed to set config: [400] "rpc error: code = Unavailable"'
            persist 'Failed to set config: [400] "fail to persist"'
            save 'Failed to set config: [400] "save failed"'
            member 'Failed to set config: [400] "http://127.0.0.1:2379 is not the client url of any member"'
            spoof 'Failed to set config: [400] "[PD:fake] does not match format \"^[a-z]+$\""'
            unknown 'Failed to set config: [400] "unexpected internal error"'
            non-json 'Failed to set config: [400] 400 Bad Request'
            multiline-error $'Failed to set config: [400] "json: error\nmore"'
            server 'Failed to set config: [500] "invalid syntax"'
            leader 'Failed to set config: [503] no leader'
            refused 'Failed to set config: Post http://127.0.0.1:2379: connection refused'
            eof 'Failed to set config: Post http://127.0.0.1:2379: EOF'
            suffix 'Success! extra'
            multiline $'Success!\nextra'
            empty ''
            failure 'Failed to set config'
        End
        It "[$1] reports an unknown outcome"
            PD_OUT=$2
            When run bash "$script" "$key" 8
            The status should equal 1
            The output should be blank
            The stderr should equal "failed to set PD parameter $key: pd-ctl did not report success"
        End
    End

    Context "cluster-version success"
        Parameters
            legacy 'Success!'
            extended 'Success! The cluster version is updated.'
        End
        It "[$1] accepts both cluster-version success formats"
            PD_OUT=$2
            When run bash "$script" cluster-version 7.5.2
            The status should be success
            The output should be blank
            The stderr should be blank
            Assert check_args -u "$http" config set cluster-version -- 7.5.2
        End
    End

    Context "cluster-version validation"
        Parameters
            400
            500
        End
        It "[$1] recognizes the semver error in a multiline reply"
            PD_OUT="Failed! [$1] {
  \"error\": \"[PD:semver:ErrSemverNewVersion]invalid version\"
}"
            When run bash "$script" cluster-version -1
            The status should equal 112
            The output should be blank
            The stderr should equal "failed to set PD parameter cluster-version: rejected by PD"
            Assert check_args -u "$http" config set cluster-version -- -1
        End
    End

    Context "uncertain cluster-version replies"
        Parameters
            persist 'Failed! [500] { "error": "[PD:etcd:ErrEtcdKVPut]failed" }'
            leader 'Failed! [503] no leader'
            refused 'Failed! Post http://127.0.0.1:2379: connection refused'
            failure 'Failed! invalid version'
            bad-prefix 'Success!x'
            empty ''
        End
        It "[$1] reports an unknown outcome"
            PD_OUT=$2
            When run bash "$script" cluster-version 7.5.2
            The status should equal 1
            The output should be blank
            The stderr should equal "failed to set PD parameter cluster-version: pd-ctl did not report success"
        End
    End

    Context "client failure"
        Parameters
            1 'Failed to set config: [400] "invalid syntax"'
            2 'Success!'
            124 ''
        End
        It "[$1] prioritizes a nonzero client exit over the reply"
            PD_STATUS=$1
            PD_OUT=$2
            When run bash "$script" "$key" 8
            The status should equal 1
            The output should be blank
            The stderr should equal "failed to set PD parameter $key: pd-ctl exited with an error"
        End
    End

    It "rejects removal before loading common.sh or calling pd-ctl"
        echo 'exit 42' > "$dir/common.sh"
        When run bash "$script" "$key"
        The status should equal 112
        The output should be blank
        The stderr should equal "failed to remove PD parameter $key: online removal is unsupported"
        The path "$PD_ARGS" should not be exist
    End

    Context "invalid arguments"
        Parameters
            'no arguments'
            'empty key' '' 8
            'empty argument' ''
            'extra argument' "$key" 8 extra
        End
        It "[$1] rejects invalid arguments before loading common.sh or calling pd-ctl"
            shift
            echo 'exit 42' > "$dir/common.sh"
            When run bash "$script" "$@"
            The status should equal 112
            The output should be blank
            The stderr should equal "PD config update requires a parameter name and a value"
            The path "$PD_ARGS" should not be exist
        End
    End

    Context "value boundaries"
        Parameters
            empty ''
            literal "a b * \$1"
            multiline $'a\nb'
            negative '-1'
            flag '--help'
        End
        It "[$1] passes the value as one unchanged argument"
            When run bash "$script" replication.isolation-level "$2"
            The status should be success
            Assert check_args -u "$http" config set -- replication.isolation-level "$2"
        End
    End

    update_twice() {
        bash "$script" "$key" 8 && bash "$script" "$key" 8
    }

    It "repeats the same update with identical arguments"
        When call update_twice
        The status should be success
        Assert check_args -u "$http" config set -- "$key" 8 -u "$http" config set -- "$key" 8
    End

    Context "sensitive replies"
        Parameters
            validation "$key" 112 0 'Failed to set config: [400] "leader-schedule-policy secret-value is invalid"' ''
            version cluster-version 112 0 'Failed! [500] "[PD:semver:ErrSemverNewVersion]secret-value"' ''
            storage "$key" 1 0 'Failed to set config: [400] "[PD:etcd:ErrEtcdKVPut]secret-value"' ''
            transaction "$key" 1 0 'Failed to set config: [400] "etcdserver: secret-value"' ''
            mixed "$key" 1 0 'stdout secret-value' 'stderr secret-value'
            client "$key" 1 1 'stdout secret-value' 'stderr secret-value'
        End
        It "[$1] reports the key without leaking the submitted value or client replies"
            PD_STATUS=$4
            PD_OUT=$5
            PD_ERR=$6
            When run bash "$script" "$2" secret-value
            The status should equal "$3"
            The output should be blank
            The stderr should include "$2"
            The stderr should not include "secret-value"
        End
    End

    within_budget() {
        local bytes
        read -r bytes
        [[ $bytes -le 150 ]]
    }

    Context "diagnostic size with the longest PD key"
        Parameters
            removal 112 0 ''
            rejection 112 0 'Failed to set config: [400] "invalid syntax"' bad
            unknown 1 0 'Failed to set config: [503] no leader' bad
            client 1 1 '' bad
        End
        It "[$1] fits the full key on one line within 150 bytes"
            export LC_ALL=C
            key=replication-mode.dr-auto-sync.wait-recover-timeout
            PD_STATUS=$3
            PD_OUT=$4
            When run bash "$script" "$key" "${@:5}"
            The status should equal "$2"
            The output should be blank
            The stderr should include "$key"
            The stderr should not include $'\n'
            The stderr length should satisfy within_budget
        End
    End
End
