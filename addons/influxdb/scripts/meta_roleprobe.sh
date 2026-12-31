#!/bin/bash

set -e

source /scripts/internal_tls.sh

export PATH="$PATH:/tools"

res=$(meta_request status)
me=$(echo "$res" | jq '.raftAddr' -r)
leader=$(echo "$res" | jq '.leader' -r)
if [ "$me" = "$leader" ]; then
    echo "leader"
else
    echo "follower"
fi
