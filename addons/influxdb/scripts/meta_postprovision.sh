#!/bin/bash

set -e

source /scripts/internal_tls.sh

replicas=$(echo "${POD_FQDN_LIST}" | tr ',' '\n')
for replica in $replicas; do
    echo "$replica" 1>&2
    internal_ctl add-meta "$replica:8091" 1>&2
done
