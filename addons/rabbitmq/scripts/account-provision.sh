#!/bin/sh
set +x
set -eu

fail() {
  echo "$1" >&2
  exit 1
}

[ -n "${KB_ACCOUNT_NAME:-}" ] || fail "KB_ACCOUNT_NAME is required"
[ -n "${KB_ACCOUNT_PASSWORD:-}" ] || fail "KB_ACCOUNT_PASSWORD is required"
[ -n "${RABBITMQ_NODENAME:-}" ] || fail "RABBITMQ_NODENAME is required"

# KubeBlocks supplies the literal statement and the account values separately.
# shellcheck disable=SC2016
[ "${KB_ACCOUNT_STATEMENT:-}" = 'rabbitmqctl change_password ${KB_ACCOUNT_NAME} ${KB_ACCOUNT_PASSWORD}' ] ||
  fail "Unsupported RabbitMQ account statement"

account_command() {
  rabbitmqctl --longnames -q -n "$RABBITMQ_NODENAME" "$1" -- "$KB_ACCOUNT_NAME" "$KB_ACCOUNT_PASSWORD" >/dev/null 2>&1
}

account_command change_password || fail "RabbitMQ password update failed"
account_command authenticate_user || fail "RabbitMQ password verification failed"
