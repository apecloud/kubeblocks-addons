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
        Assert check_args -u https://127.0.0.1:2379 --cacert /etc/pki/cluster-tls/ca.pem \
            --cert /etc/pki/cluster-tls/cert.pem --key /etc/pki/cluster-tls/key.pem config set -- "$key" 8
    End

    Context "ordinary replies"
        Parameters
            suffix 'Success! extra'
            multiline $'Success!\nextra'
            empty ''
            failure 'Failed to set config'
        End
        It "[$1] rejects a zero exit without an exact success reply"
            PD_OUT=$2
            When run bash "$script" "$key" 8
            The status should equal 1
            The stderr should include "$key"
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

    Context "cluster-version failure"
        Parameters
            failure 'Failed! invalid version'
            bad-prefix 'Success!x'
        End
        It "[$1] rejects invalid cluster-version replies"
            PD_OUT=$2
            When run bash "$script" cluster-version 7.5.2
            The status should equal 1
            The stderr should include "cluster-version"
        End
    End

    It "maps a nonzero exit to 1 even when the reply indicates success"
        PD_STATUS=2
        When run bash "$script" "$key" 8
        The status should equal 1
        The stderr should include "$key"
    End

    Context "invalid arguments"
        Parameters
            'no arguments'
            'empty key' '' 8
            'key only' "$key"
            'extra argument' "$key" 8 extra
        End
        It "[$1] rejects invalid arguments before loading common.sh or calling pd-ctl"
            shift
            echo 'exit 42' > "$dir/common.sh"
            When run bash "$script" "$@"
            The status should equal 1
            The stderr should include "requires a parameter name and a value"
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
            0
            1
        End
        It "[$1] reports the key without leaking the submitted value or client replies"
            PD_OUT='stdout secret-value'
            PD_ERR='stderr secret-value'
            PD_STATUS=$1
            When run bash "$script" "$key" secret-value
            The status should equal 1
            The output should be blank
            The stderr should include "$key"
            The stderr should not include "secret-value"
        End
    End
End
