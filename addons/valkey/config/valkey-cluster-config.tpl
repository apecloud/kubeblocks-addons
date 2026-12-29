# Valkey Cluster (sharding) configuration template.
# This file is rendered as a Go template by KubeBlocks.
# Available variables correspond to the vars[] in ComponentDefinition.
#
bind * -::*
tcp-backlog 511
timeout 0
tcp-keepalive 300
daemonize no
pidfile /var/run/valkey_6379.pid

loglevel notice

databases 16
always-show-logo no
set-proc-title yes

# Persistence
stop-writes-on-bgsave-error yes
rdbcompression yes
rdbchecksum yes
dbfilename dump.rdb
rdb-del-sync-files no

# Replication (intra-shard primary->replica)
replica-serve-stale-data yes
replica-read-only yes
repl-diskless-sync yes
repl-diskless-sync-delay 5
repl-diskless-load disabled
repl-disable-tcp-nodelay no

# Cluster (Valkey Cluster / sharding mode)
# server-start.sh sets the persistence, identity and log paths from the PVC.
cluster-enabled yes
# A new shard has no replicas until resharding finishes. Keep existing
# replicas with their shard while the new primary acquires slots.
cluster-allow-replica-migration no
cluster-node-timeout 5000
# Keep Valkey's replica-validity safety default: a replica whose data is too
# stale must not win an election.
# Require full slot coverage before serving: fail loudly on missing slots
# instead of silently serving a partial keyspace.
cluster-require-full-coverage yes

# AOF
appendonly yes
appendfilename "appendonly.aof"
appenddirname "appendonlydir"
appendfsync everysec
no-appendfsync-on-rewrite no
auto-aof-rewrite-percentage 100
auto-aof-rewrite-min-size 67108864
aof-use-rdb-preamble yes

# Slow log
slowlog-log-slower-than 10000
slowlog-max-len 128

# Data structures
hash-max-listpack-entries 128
hash-max-listpack-value 64
list-max-listpack-size -2
set-max-intset-entries 512
zset-max-listpack-entries 128
zset-max-listpack-value 64

# IO threads -- use roughly half of available CPUs, capped at 8.
# Setting 1 disables multi-threading (same as not setting it).
{{- $cpu := index . "PHY_CPU" | default 0 | int }}
{{- if gt $cpu 1 }}
io-threads {{ min (max (div $cpu 2) 1) 8 }}
{{- else }}
io-threads 1
{{- end }}
io-threads-do-reads yes

# Memory policy
maxmemory-policy noeviction
{{- $mem := index . "PHY_MEMORY" | default 0 | int }}
{{- if gt $mem 0 }}
maxmemory {{ mulf $mem 0.8 | int }}
{{- end }}
