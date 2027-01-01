[mysqld]
binlog_format = ROW
default_storage_engine = InnoDB
innodb_autoinc_lock_mode = 2
innodb_flush_log_at_trx_commit = 1
innodb_buffer_pool_size = 128M
max_connections = 200

# Galera / wsrep
wsrep_on = ON
wsrep_provider = /usr/lib/galera/libgalera_smm.so
# mariabackup keeps the donor writable during transfer. Its credentials live
# only in /run/mariadb-sst/sst.cnf on tmpfs. Keep at least 50% of the PVC free
# for the joiner's staged backup. Use rsync for rollback and switch to it
# before each cross-major upgrade (11.4 -> 11.8 -> 12.0).
wsrep_sst_method = {{ if .galeraLegacyRsync }}rsync{{ else }}mariabackup{{ end }}
wsrep_slave_threads = 4
wsrep_log_conflicts = ON
