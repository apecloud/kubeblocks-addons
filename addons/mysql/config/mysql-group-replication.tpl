[mysqld]
binlog_checksum=NONE
# Load Group Replication and Clone on the mysqld command line because
# reconfiguring this file can collapse repeated plugin_load_add entries.
loose_group_replication_recovery_get_public_key=ON
loose_group_replication_start_on_boot=off
loose_group_replication_bootstrap_group=off
