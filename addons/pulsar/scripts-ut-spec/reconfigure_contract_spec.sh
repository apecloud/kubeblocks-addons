# shellcheck shell=sh

Describe 'Helm broker reconfigure contract'
  work="$SHELLSPEC_TMPBASE/pulsar-contract"

  render_brokers() {
    helm template pulsar "$work/pulsar" \
      --show-only templates/scripts.yaml --show-only templates/cmpv-broker.yaml \
      --show-only templates/cmpd-broker-2.yaml --show-only templates/cmpd-broker-3.yaml \
      --show-only templates/cmpd-broker-4.yaml "$@"
  }

  build_chart() {
    mkdir -p "$work/home/bin" "$work/home/conf" &&
      cp -R .. "$work/pulsar" && cp -R ../../kblib "$work/kblib" &&
      helm dependency build "$work/pulsar" > /dev/null &&
      render_brokers > "$work/default.yaml" &&
      render_brokers --set-string image.registry=registry.example.org:5000 \
        --set-string images.v4_0_6.broker.repository=custom/pulsar \
        --set-string images.v4_0_6.broker.tag=9.9.9 > "$work/custom.yaml" || return 1
    yq -er 'select(.kind == "ConfigMap" and .metadata.name == "pulsar-scripts") |
      .data."reconfigure-broker.sh"' "$work/default.yaml" > "$work/reconfigure-broker.sh" || return 1
    touch "$work/home/conf/client.conf"
    cat > "$work/home/bin/pulsar-admin" <<'MOCK'
#!/bin/sh
printf '%s\n' "$PULSAR_BROKER_MAJOR" "$@" > "$PULSAR_HOME/args"
printf 'HTTP %s secret-value\n' "$MOCK_HTTP" >&2
[ "$MOCK_HTTP" = 200 ]
MOCK
    chmod +x "$work/reconfigure-broker.sh" "$work/home/bin/pulsar-admin"
  }
  BeforeAll 'build_chart'

  broker_definition() {
    MAJOR="$2" yq -e 'select(.kind == "ComponentDefinition" and
      (.metadata.name | test("^pulsar-broker-" + strenv(MAJOR) + "-")))' "$work/$1.yaml"
  }

  check_definition() {
    broker_definition "$1" "$2" > "$work/broker.yaml" || return 1
    image=$(VERSION="$3" yq -er 'select(.kind == "ComponentVersion" and .metadata.name == "pulsar-broker") |
      .spec.releases[] | select(.name == strenv(VERSION)) | .images.broker' "$work/$1.yaml") || return 1
    case "$image" in *:"$3") ;; *) return 1 ;; esac
    if [ "$1-$2" = custom-4 ]; then
      [ "$image" = registry.example.org:5000/custom/pulsar:4.0.6 ] || return 1
    fi
    IMAGE="$image" yq -e '
      (.spec.configs[0].reconfigure.exec.image == strenv(IMAGE)) and
      (.spec.configs[0].reconfigure.exec.container == "broker") and
      ([.. | select(has("exec")) | .exec.image | select(. != null and . != "")] | length == 1) and
      ([.. | select(has("exec")) | .exec.container | select(. != null and . != "")] | length == 1) and
      (.spec.scripts[] | select(.name == "pulsar-scripts") | .template == "pulsar-scripts") and
      (.spec.runtime.containers[] | select(.name == "broker") | .volumeMounts |
        (map(.mountPath) | contains(["/kb-scripts", "/opt/pulsar/conf"])))
    ' "$work/broker.yaml" > /dev/null
  }

  Context 'default and overridden images and broker mounts'
    Parameters
      default 2 2.11.2
      default 3 3.0.2
      default 4 4.0.6
      custom 2 2.11.2
      custom 3 3.0.2
      custom 4 4.0.6
    End
    It "binds only the $3 broker image and container with $1 values"
      When call check_definition "$1" "$2" "$3"
      The status should be success
    End
  End

  invoke_wrapper() {
    expected_rc=$1
    message=$2
    shift 2
    rm -f "$PULSAR_HOME/args"
    rc=0
    /bin/sh -c "$wrapper" -- "$@" > "$work/out" 2> "$work/err" || rc=$?
    [ "$rc" = "$expected_rc" ] && [ ! -s "$work/out" ] || return 1
    if [ -n "$message" ]; then
      printf '%s\n' "$message" | cmp - "$work/err" || return 1
    else
      [ ! -s "$work/err" ] || return 1
    fi
    if [ "$#" = 0 ] || { [ "$#" = 1 ] && [ "$major" != 4 ]; }; then
      [ ! -e "$PULSAR_HOME/args" ]
    elif [ "$#" = 1 ]; then
      printf '%s\n' "$major" brokers delete-dynamic-config --config "$1" | cmp - "$PULSAR_HOME/args"
    else
      printf '%s\n' "$major" brokers update-dynamic-config --config "$1" --value "$2" | cmp - "$PULSAR_HOME/args"
    fi
  }

  check_wrapper() {
    major=$1
    export PULSAR_HOME="$work/home" PULSAR_MOUNTED_CLIENT_CONF="$work/absent" MOCK_HTTP=200
    broker_definition default "$major" > "$work/broker.yaml" || return 1
    yq -e '.spec.configs[0].reconfigure.exec.command |
      (length == 4 and .[0] == "/bin/sh" and .[1] == "-c" and .[3] == "--")' \
      "$work/broker.yaml" > /dev/null || return 1
    # Redirect only the mount point to the executable extracted from the ConfigMap.
    wrapper=$(yq -er '.spec.configs[0].reconfigure.exec.command[2]' "$work/broker.yaml" |
      sed 's|/kb-scripts/|"$work"/|g')
    export work
    invoke_wrapper 112 'missing parameter name' || return 1
    if [ "$major" = 4 ]; then
      invoke_wrapper 0 '' key || return 1
    else
      invoke_wrapper 112 "key: dynamic config removal is unsupported on Pulsar $major.x" key || return 1
    fi
    invoke_wrapper 0 '' key '' && invoke_wrapper 0 '' key 'a  b' || return 1
    MOCK_HTTP=412
    invoke_wrapper 112 'key: pulsar-admin update-dynamic-config rejected with HTTP 412' key value || return 1
    MOCK_HTTP=503
    invoke_wrapper 1 'key: pulsar-admin update-dynamic-config failed with HTTP 503' key value
  }

  Context 'rendered commands'
    Parameters:value 2 3 4
    It "forwards argv, status and sanitized stderr on Pulsar $1"
      When call check_wrapper "$1"
      The status should be success
    End
  End
End
