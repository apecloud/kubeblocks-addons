#!/bin/bash
# log info file
function DP_log() {
	msg=$1
	local curr_date=$(date -u '+%Y-%m-%d %H:%M:%S')
	echo "${curr_date} INFO: $msg"
}

# log error info
function DP_error_log() {
	msg=$1
	local curr_date=$(date -u '+%Y-%m-%d %H:%M:%S')
	echo "${curr_date} ERROR: $msg"
}

# Get file names without extensions based on the incoming file path
function DP_get_file_name_without_ext() {
	local fileName=$1
	local file_without_ext=${fileName%.*}
	echo $(basename ${file_without_ext})
}

# Save backup status info file for syncing progress.
# timeFormat: %Y-%m-%dT%H:%M:%SZ
function DP_save_backup_status_info() {
	local totalSize=$1
	local startTime=$2
	local stopTime=$3
	local timeZone=$4
	local extras=$5
	local timeZoneStr=""
	if [ ! -z ${timeZone} ]; then
		timeZoneStr=",\"timeZone\":\"${timeZone}\""
	fi
	if [ -z "${stopTime}" ]; then
		echo "{\"totalSize\":\"${totalSize}\"}" >${DP_BACKUP_INFO_FILE}
	elif [ -z "${startTime}" ]; then
		echo "{\"totalSize\":\"${totalSize}\",\"extras\":[${extras}],\"timeRange\":{\"end\":\"${stopTime}\"${timeZoneStr}}}" >${DP_BACKUP_INFO_FILE}
	else
		echo "{\"totalSize\":\"${totalSize}\",\"extras\":[${extras}],\"timeRange\":{\"start\":\"${startTime}\",\"end\":\"${stopTime}\"${timeZoneStr}}}" >${DP_BACKUP_INFO_FILE}
	fi
}

# Clean up expired logfiles.
# Default interval is 60s
# Default rootPath is /
function DP_purge_expired_files() {
	local currentUnix="${1:?missing current unix}"
	local last_purge_time="${2:?missing last_purge_time}"
	local root_path=${3:-"/"}
	local interval_seconds=${4:-60}
	local diff_time=$((${currentUnix} - ${last_purge_time}))
	if [[ -z ${DP_TTL_SECONDS} || ${diff_time} -lt ${interval_seconds} ]]; then
		return
	fi
	expiredUnix=$((${currentUnix} - ${DP_TTL_SECONDS}))
	files=$(datasafed list -f --recursive --older-than ${expiredUnix} ${root_path})
	for file in "${files[@]}"; do
		datasafed rm "$file"
		echo "$file"
	done
}

# analyze the start time of the earliest file from the datasafed backend.
# Then record the file name into dp_oldest_file.info.
# If the oldest file is no changed, exit the process.
# This can save traffic consumption.
function DP_analyze_start_time_from_datasafed() {
	local oldest_file="${1:?missing oldest file}"
	local get_start_time_from_file="${2:?missing get_start_time_from_file function}"
	local datasafed_pull="${3:?missing datasafed_pull function}"
	local info_file="${KB_BACKUP_WORKDIR}/dp_oldest_file.info"
	mkdir -p ${KB_BACKUP_WORKDIR} && cd ${KB_BACKUP_WORKDIR}
	if [ -f ${info_file} ]; then
		last_oldest_file=$(cat ${info_file})
		last_oldest_file_name=$(DP_get_file_name_without_ext ${last_oldest_file})
		if [ "$last_oldest_file" == "${oldest_file}" ]; then
			# oldest file no changed.
			${get_start_time_from_file} $last_oldest_file_name
			return
		fi
		# remove last oldest file
		if [ -f ${last_oldest_file_name} ]; then
			rm -rf ${last_oldest_file_name}
		fi
	fi
	# pull file
	${datasafed_pull} ${oldest_file}
	# record last oldest file
	echo ${oldest_file} >${info_file}
	oldest_file_name=$(DP_get_file_name_without_ext ${oldest_file})
	${get_start_time_from_file} ${oldest_file_name}
}

# get the timeZone offset for location, such as Asia/Shanghai
function getTimeZoneOffset() {
	local timeZone=${1:?missing time zone}
	if [[ $timeZone == "+"* ]] || [[ $timeZone == "-"* ]]; then
		echo ${timeZone}
		return
	fi
	local currTime=$(TZ=UTC date)
	local utcHour=$(TZ=UTC date -d "${currTime}" +"%H")
	local zoneHour=$(TZ=${timeZone} date -d "${currTime}" +"%H")
	local offset=$((${zoneHour} - ${utcHour}))
	if [ $offset -eq 0 ]; then
		return
	fi
	symbol="+"
	if [ $offset -lt 0 ]; then
		symbol="-" && offset=${offset:1}
	fi
	if [ $offset -lt 10 ]; then
		offset="0${offset}"
	fi
	echo "${symbol}${offset}:00"
}

# if the script exits with a non-zero exit code, touch a file to indicate that the backup failed,
# the sync progress container will check this file and exit if it exists
function handle_exit() {
	exit_code=$?
	if [ "$exit_code" -ne 0 ]; then
		DP_error_log "Backup failed with exit code $exit_code"
		touch "${DP_BACKUP_INFO_FILE}.exit"
		exit 1
	fi
}

function generate_backup_config() {
	clickhouse_backup_config=$(mktemp) || {
		DP_error_log "Failed to create temporary file"
		return 1
	}
	# whole config see https://github.com/Altinity/clickhouse-backup
	cat >"$clickhouse_backup_config" <<'EOF'
general:
  remote_storage: s3 # REMOTE_STORAGE, choice from: `azblob`,`gcs`,`s3`, etc; if `none` then `upload` and `download` commands will fail.
  max_file_size: 1125899906842624 # MAX_FILE_SIZE, 1PB by default, useless when upload_by_part is true, use to split data parts files by archives
  backups_to_keep_local: 0 # BACKUPS_TO_KEEP_LOCAL, how many latest local backup should be kept, 0 means all created backups will be stored on local disk, -1 means backup will keep after `create` but will delete after `create_remote` command
  backups_to_keep_remote: 0 # BACKUPS_TO_KEEP_REMOTE, how many latest backup should be kept on remote storage, 0 means all uploaded backups will be stored on remote storage.
  log_level: info # LOG_LEVEL, a choice from `debug`, `info`, `warning`, `error`
  allow_empty_backups: true # ALLOW_EMPTY_BACKUPS
  download_concurrency: 1 # DOWNLOAD_CONCURRENCY, max 255, by default, the value is round(sqrt(AVAILABLE_CPU_CORES / 2))
  upload_concurrency: 1 # UPLOAD_CONCURRENCY, max 255, by default, the value is round(sqrt(AVAILABLE_CPU_CORES / 2))
  download_max_bytes_per_second: 0 # DOWNLOAD_MAX_BYTES_PER_SECOND, 0 means no throttling
  upload_max_bytes_per_second: 0 # UPLOAD_MAX_BYTES_PER_SECOND, 0 means no throttling
  object_disk_server_side_copy_concurrency: 32
  allow_object_disk_streaming: false
  # restore schema on cluster is alway run by `INIT_CLUSTER_NAME` cluster of clickhouse, when schema restore, the ddl only runs on first pod of first shard
  restore_schema_on_cluster: "" # RESTORE_SCHEMA_ON_CLUSTER, execute all schema related SQL queries with `ON CLUSTER` clause as Distributed DDL. This isn't applicable when `use_embedded_backup_restore: true`
  upload_by_part: true # UPLOAD_BY_PART
  download_by_part: true # DOWNLOAD_BY_PART
  use_resumable_state: true # USE_RESUMABLE_STATE, allow resume upload and download according to the <backup_name>.resumable file. Resumable state is not supported for custom method in remote storage.
  restore_database_mapping: {} # RESTORE_DATABASE_MAPPING, like "src_db1:target_db1,src_db2:target_db2", restore rules from backup databases to target databases, which is useful when changing destination database, all atomic tables will be created with new UUIDs.
  restore_table_mapping: {} # RESTORE_TABLE_MAPPING, like "src_table1:target_table1,src_table2:target_table2" restore rules from backup tables to target tables, which is useful when changing destination tables.
  retries_on_failure: 3 # RETRIES_ON_FAILURE, how many times to retry after a failure during upload or download
  retries_pause: 5s # RETRIES_PAUSE, duration time to pause after each download or upload failure
  watch_interval: 1h # WATCH_INTERVAL, use only for `watch` command, backup will create every 1h
  full_interval: 24h # FULL_INTERVAL, use only for `watch` command, full backup will create every 24h
  watch_backup_name_template: "shard{shard}-{type}-{time:20060102150405}" # WATCH_BACKUP_NAME_TEMPLATE, used only for `watch` command, macros values will apply from `system.macros` for time:XXX, look format in https://go.dev/src/time/format.go
  sharded_operation_mode: none # SHARDED_OPERATION_MODE, how different replicas will shard backing up data for tables. Options are: none (no sharding), table (table granularity), database (database granularity), first-replica (on the lexicographically sorted first active replica). If left empty, then the "none" option will be set as default.
  cpu_nice_priority: 15 # CPU niceness priority, to allow throttling CPU intensive operation, more details https://manpages.ubuntu.com/manpages/xenial/man1/nice.1.html
  io_nice_priority: "idle" # IO niceness priority, to allow throttling DISK intensive operation, more details https://manpages.ubuntu.com/manpages/xenial/man1/ionice.1.html
  rbac_backup_always: true # always, backup RBAC objects
  rbac_resolve_conflicts: "recreate" # action, when RBAC object with the same name already exists, allow "recreate", "ignore", "fail" values
clickhouse:
  username: default # CLICKHOUSE_USERNAME
  password: "" # CLICKHOUSE_PASSWORD
  host: localhost # CLICKHOUSE_HOST, To make backup data `clickhouse-backup` requires access to the same file system as clickhouse-server, so `host` should localhost or address of another docker container on the same machine, or IP address bound to some network interface on the same host.
  port: 9000 # CLICKHOUSE_PORT, don't use 8123, clickhouse-backup doesn't support HTTP protocol
  disk_mapping: {} # CLICKHOUSE_DISK_MAPPING, use this mapping when your `system.disks` are different between the source and destination clusters during backup and restore process. The format for this env variable is "disk_name1:disk_path1,disk_name2:disk_path2". For YAML please continue using map syntax. If destination disk is different from source backup disk then you need to specify the destination disk in the config file: disk_mapping: disk_destination: /var/lib/clickhouse/disks/destination `disk_destination` needs to be referenced in backup (source config), and all names from this map (`disk:path`) shall exist in `system.disks` on destination server. During download of the backup from remote location (s3), if `name` is not present in `disk_mapping` (on the destination server config too) then `default` disk path will used for download. `disk_mapping` is used to understand during download where downloaded parts shall be unpacked (which disk) on destination server and where to search for data parts directories during restore.
  skip_tables: # CLICKHOUSE_SKIP_TABLES, the list of tables (pattern are allowed) which are ignored during backup and restore process The format for this env variable is "pattern1,pattern2,pattern3". For YAML please continue using list syntax
    - system.*
    - INFORMATION_SCHEMA.*
    - information_schema.*
  skip_table_engines: [] # CLICKHOUSE_SKIP_TABLE_ENGINES, the list of tables engines which are ignored during backup, upload, download, restore process The format for this env variable is "Engine1,Engine2,engine3". For YAML please continue using list syntax
  skip_disks: [] # CLICKHOUSE_SKIP_DISKS, list of disk names which are ignored during create, upload, download and restore command The format for this env variable is "Engine1,Engine2,engine3". For YAML please continue using list syntax
  skip_disk_types: [] # CLICKHOUSE_SKIP_DISK_TYPES, list of disk types which are ignored during create, upload, download and restore command The format for this env variable is "Engine1,Engine2,engine3". For YAML please continue using list syntax
  timeout: 5m # CLICKHOUSE_TIMEOUT
  freeze_by_part: false # CLICKHOUSE_FREEZE_BY_PART, allow freezing by part instead of freezing the whole table
  freeze_by_part_where: "" # CLICKHOUSE_FREEZE_BY_PART_WHERE, allow parts filtering during freezing when freeze_by_part: true
  secure: false # CLICKHOUSE_SECURE, use TLS encryption for connection
  skip_verify: false # CLICKHOUSE_SKIP_VERIFY, skip certificate verification and allow potential certificate warnings
  sync_replicated_tables: true # CLICKHOUSE_SYNC_REPLICATED_TABLES
  tls_key: "" # CLICKHOUSE_TLS_KEY, filename with TLS key file
  tls_cert: "" # CLICKHOUSE_TLS_CERT, filename with TLS certificate file
  tls_ca: "" # CLICKHOUSE_TLS_CA, filename with TLS custom authority file
  log_sql_queries: true # CLICKHOUSE_LOG_SQL_QUERIES, logging `clickhouse-backup` SQL queries on `info` level, when true, `debug` level when false
  debug: false # CLICKHOUSE_DEBUG
  config_dir: "/opt/bitnami/clickhouse/etc" # CLICKHOUSE_CONFIG_DIR
  restart_command: "sql:SYSTEM SHUTDOWN" # CLICKHOUSE_RESTART_COMMAND, use this command when restoring with --rbac, --rbac-only or --configs, --configs-only options will split command by ; and execute one by one, all errors will logged and ignore available prefixes - sql: will execute SQL query - exec: will execute command via shell
  ignore_not_exists_error_during_freeze: true # CLICKHOUSE_IGNORE_NOT_EXISTS_ERROR_DURING_FREEZE, helps to avoid backup failures when running frequent CREATE / DROP tables and databases during backup, `clickhouse-backup` will ignore `code: 60` and `code: 81` errors during execution of `ALTER TABLE ... FREEZE`
  check_replicas_before_attach: true # CLICKHOUSE_CHECK_REPLICAS_BEFORE_ATTACH, helps avoiding concurrent ATTACH PART execution when restoring ReplicatedMergeTree tables
  default_replica_path: "/clickhouse/tables/{layer}/{shard}/{database}/{table}" # CLICKHOUSE_DEFAULT_REPLICA_PATH, will use during restore Replicated tables without macros in replication_path if replica already exists, to avoid restoring conflicts
  default_replica_name: "{replica}" # CLICKHOUSE_DEFAULT_REPLICA_NAME, will use during restore Replicated tables without macros in replica_name if replica already exists, to avoid restoring conflicts
  use_embedded_backup_restore: false # CLICKHOUSE_USE_EMBEDDED_BACKUP_RESTORE, use BACKUP / RESTORE SQL statements instead of regular SQL queries to use features of modern ClickHouse server versions
  embedded_backup_disk: "" # CLICKHOUSE_EMBEDDED_BACKUP_DISK - disk from system.disks which will use when `use_embedded_backup_restore: true`
  backup_mutations: true # CLICKHOUSE_BACKUP_MUTATIONS, allow backup mutations from system.mutations WHERE is_done=0 and apply it during restore
  restore_as_attach: false # CLICKHOUSE_RESTORE_AS_ATTACH, allow restore tables which have inconsistent data parts structure and mutations in progress
  check_parts_columns: true # CLICKHOUSE_CHECK_PARTS_COLUMNS, check data types from system.parts_columns during create backup to guarantee mutation is complete
  max_connections: 0 # CLICKHOUSE_MAX_CONNECTIONS, how many parallel connections could be opened during operations
s3:
  access_key: "" # S3_ACCESS_KEY
  secret_key: "" # S3_SECRET_KEY
  bucket: "" # S3_BUCKET
  endpoint: "" # S3_ENDPOINT
  region: us-east-1 # S3_REGION
  acl: private # S3_ACL, AWS changed S3 defaults in April 2023 so that all new buckets have ACL disabled: https://aws.amazon.com/blogs/aws/heads-up-amazon-s3-security-changes-are-coming-in-april-of-2023/ They also recommend that ACLs are disabled: https://docs.aws.amazon.com/AmazonS3/latest/userguide/ensure-object-ownership.html use `acl: ""` if you see "api error AccessControlListNotSupported: The bucket does not allow ACLs"
  assume_role_arn: "" # S3_ASSUME_ROLE_ARN
  force_path_style: false # S3_FORCE_PATH_STYLE
  path: "" # S3_PATH, `system.macros` values can be applied as {macro_name}
  object_disk_path: "" # S3_OBJECT_DISK_PATH, path for backup of part from clickhouse object disks, if object disks present in clickhouse, then shall not be zero and shall not be prefixed by `path`
  disable_ssl: false # S3_DISABLE_SSL
  compression_level: 1 # S3_COMPRESSION_LEVEL
  compression_format: tar # S3_COMPRESSION_FORMAT, allowed values tar, lz4, bzip2, gzip, sz, xz, brortli, zstd, `none` for upload data part folders as is look at details in https://docs.aws.amazon.com/AmazonS3/latest/userguide/UsingKMSEncryption.html
  sse: "" # S3_SSE, empty (default), AES256, or aws:kms
  sse_customer_algorithm: "" # S3_SSE_CUSTOMER_ALGORITHM, encryption algorithm, for example, AES256
  sse_customer_key: "" # S3_SSE_CUSTOMER_KEY, customer-provided encryption key use `openssl rand 32 > aws_sse.key` and `cat aws_sse.key | base64`
  sse_customer_key_md5: "" # S3_SSE_CUSTOMER_KEY_MD5, 128-bit MD5 digest of the encryption key according to RFC 1321 use `cat aws_sse.key | openssl dgst -md5 -binary | base64`
  sse_kms_key_id: "" # S3_SSE_KMS_KEY_ID, if S3_SSE is aws:kms then specifies the ID of the Amazon Web Services Key Management Service
  sse_kms_encryption_context: "" # S3_SSE_KMS_ENCRYPTION_CONTEXT, base64-encoded UTF-8 string holding a JSON with the encryption context Specifies the Amazon Web Services KMS Encryption Context to use for object encryption. This is a collection of non-secret key-value pairs that represent additional authenticated data. When you use an encryption context to encrypt data, you must specify the same (an exact case-sensitive match) encryption context to decrypt the data. An encryption context is supported only on operations with symmetric encryption KMS keys
  disable_cert_verification: false # S3_DISABLE_CERT_VERIFICATION
  use_custom_storage_class: false # S3_USE_CUSTOM_STORAGE_CLASS
  storage_class: STANDARD # S3_STORAGE_CLASS, by default allow only from list https://github.com/aws/aws-sdk-go-v2/blob/main/service/s3/types/enums.go#L787-L799
  concurrency: 1 # S3_CONCURRENCY
  max_parts_count: 2000 # S3_MAX_PARTS_COUNT, number of parts for S3 multipart uploads
  allow_multipart_download: false # S3_ALLOW_MULTIPART_DOWNLOAD, allow faster multipart download speed, but will require additional disk space, download_concurrency * part size in worst case
  checksum_algorithm: "" # S3_CHECKSUM_ALGORITHM, use it when you use object lock which allow to avoid delete keys from bucket until some timeout after creation, use CRC32 as fastest
  object_labels: {} # S3_OBJECT_LABELS, allow setup metadata for each object during upload, use {macro_name} from system.macros and {backupName} for current backup name The format for this env variable is "key1:value1,key2:value2". For YAML please continue using map syntax
  custom_storage_class_map: {} # S3_CUSTOM_STORAGE_CLASS_MAP, allow setup storage class depending on the backup name regexp pattern, format nameRegexp > className
  request_payer: "" # S3_REQUEST_PAYER, define who will pay to request, look https://docs.aws.amazon.com/AmazonS3/latest/userguide/RequesterPaysBuckets.html for details, possible values requester, if empty then bucket owner
  debug: false # S3_DEBUG
  retry_mode: adaptive
EOF
	export CLICKHOUSE_BACKUP_CONFIG="$clickhouse_backup_config"
}

function getToolConfigValue() {
    local var=$1
    cat $toolConfig | grep "${var}[[:space:]]*=" | awk '{print $NF}'
}

function configure_clickhouse_backup_custom_storage_if_encrypted() {
	if [[ -z "${DATASAFED_ENCRYPTION_ALGORITHM:-}" && -z "${DATASAFED_ENCRYPTION_PASS_PHRASE:-}" ]]; then
		return 0
	fi

	local custom_storage_dir="${KB_BACKUP_WORKDIR:-/tmp}/clickhouse-backup-custom-storage"
	local custom_storage_script="${custom_storage_dir}/storage.sh"
	mkdir -p "$custom_storage_dir"
	cat >"$custom_storage_script" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

function init_datasafed() {
	export PATH="$PATH:${DP_DATASAFED_BIN_PATH:-}"
	export DATASAFED_BACKEND_BASE_PATH="${S3_PATH:?S3_PATH is required}"
}

function clickhouse_query() {
	local ch_port="${CLICKHOUSE_PORT:-9000}"
	local ch_args=(--user "${CLICKHOUSE_USERNAME}" --password "${CLICKHOUSE_PASSWORD}" --host "${CLICKHOUSE_HOST}" --port "$ch_port" --connect_timeout=5)
	if [[ "${CLICKHOUSE_SECURE:-false}" == "true" ]]; then
		ch_args+=(--secure --accept-invalid-certificate)
	fi
	clickhouse-client "${ch_args[@]}" --query "$1"
}

function list_local_disks() {
	clickhouse_query "SELECT concat(name, ':', trim(TRAILING '/' FROM path)) FROM system.disks FORMAT TSVRaw"
}

function upload_backup() {
	local backup_name="${1:?missing backup name}"
	local diff_from_remote="${2:-}"
	local uploaded_files=0
	local disk
	[[ -n "$diff_from_remote" ]] && echo "datasafed custom storage uploads backup '$backup_name' without remote link-dest '$diff_from_remote'" >&2
	init_datasafed
	while IFS= read -r disk; do
		[[ -z "$disk" ]] && continue
		local disk_name="${disk%%:*}"
		local disk_path="${disk#*:}"
		local backup_dir="${disk_path%/}/backup/${backup_name}"
		[[ -d "$backup_dir" ]] || continue
		while IFS= read -r local_file; do
			local relative_path="${local_file#"$backup_dir"/}"
			local remote_file="/${backup_name}/${disk_name}/${relative_path}"
			datasafed push "$local_file" "$remote_file"
			if [[ "$relative_path" == "metadata.json" ]]; then
				# Incremental restore stages parent metadata from this native path.
				datasafed push "$local_file" "/${backup_name}/metadata.json"
			fi
			uploaded_files=$((uploaded_files + 1))
		done < <(find "$backup_dir" -type f -print)
	done < <(list_local_disks)
	if [[ "$uploaded_files" -eq 0 ]]; then
		echo "No local files found for backup '$backup_name'" >&2
		exit 1
	fi
}

function list_backups() {
	local backup_name
	local metadata_file
	init_datasafed
	while IFS= read -r backup_name; do
		[[ -z "$backup_name" ]] && continue
		backup_name="${backup_name#./}"
		backup_name="${backup_name#/}"
		backup_name="${backup_name%%/*}"
		[[ -z "$backup_name" ]] && continue
		metadata_file="$(mktemp)" || exit 1
		if datasafed pull "/${backup_name}/metadata.json" "$metadata_file" >/dev/null 2>&1; then
			clickhouse-local --input-format JSONEachRow --output-format JSONEachRow --query "SELECT *, creation_date AS upload_date FROM table" <"$metadata_file"
		fi
		rm -f "$metadata_file"
	done < <(datasafed list -d / 2>/dev/null | sort -u || true)
}

function download_backup() {
	local backup_name="${1:?missing backup name}"
	local downloaded_files=0
	local disk
	init_datasafed
	while IFS= read -r disk; do
		[[ -z "$disk" ]] && continue
		local disk_name="${disk%%:*}"
		local disk_path="${disk#*:}"
		local backup_dir="${disk_path%/}/backup/${backup_name}"
		local remote_prefix="/${backup_name}/${disk_name}"
		local remote_file
		mkdir -p "$backup_dir"
		while IFS= read -r remote_file; do
			[[ -z "$remote_file" ]] && continue
			remote_file="/${remote_file#./}"
			remote_file="/${remote_file#/}"
			case "$remote_file" in
			"$remote_prefix"/*) ;;
			*) continue ;;
			esac
			local relative_path="${remote_file#"$remote_prefix"/}"
			local local_file="${backup_dir}/${relative_path}"
			mkdir -p "$(dirname "$local_file")"
			datasafed pull "$remote_file" "$local_file"
			downloaded_files=$((downloaded_files + 1))
		done < <(datasafed list -f --recursive "$remote_prefix" 2>/dev/null || true)
	done < <(list_local_disks)
	if [[ "$downloaded_files" -eq 0 ]]; then
		echo "No remote files found for backup '$backup_name'" >&2
		exit 1
	fi
}

function delete_backup() {
	local backup_name="${1:?missing backup name}"
	init_datasafed
	datasafed rm -r "/${backup_name}"
}

action="${1:?missing action}"
shift
case "$action" in
upload) upload_backup "$@" ;;
list) list_backups ;;
download) download_backup "$@" ;;
delete) delete_backup "$@" ;;
*)
	echo "Unknown action '$action'" >&2
	exit 1
	;;
esac
EOF
	chmod +x "$custom_storage_script"

	export PATH="$PATH:${DP_DATASAFED_BIN_PATH:-}"
	export REMOTE_STORAGE=custom
	export USE_RESUMABLE_STATE=false
	export CUSTOM_UPLOAD_COMMAND="$custom_storage_script upload {{ .backupName }} {{ .diffFromRemote }}"
	export CUSTOM_DOWNLOAD_COMMAND="$custom_storage_script download {{ .backupName }}"
	export CUSTOM_DELETE_COMMAND="$custom_storage_script delete {{ .backupName }}"
	export CUSTOM_LIST_COMMAND="$custom_storage_script list"
	DP_log "ClickHouse backup encryption detected; using datasafed custom remote storage."
}

function set_clickhouse_backup_config_env() {
	toolConfig=/etc/datasafed/datasafed.conf
	if [ ! -f ${toolConfig} ]; then
		DP_error_log "Config file not found: ${toolConfig}"
		exit 1
	fi

	local provider=$(getToolConfigValue "provider")
	local access_key_id=$(getToolConfigValue "access_key_id")
	local secret_access_key=$(getToolConfigValue "secret_access_key")
	local region=$(getToolConfigValue "region")
	local endpoint=$(getToolConfigValue "endpoint")
	local bucket=$(getToolConfigValue "root")
	local chunk_size=$(getToolConfigValue "chunk_size")

	if [[ ! $endpoint =~ ^https?:// ]]; then
		endpoint="https://${endpoint}"
	fi

	if [[ "$provider" == "Alibaba" ]]; then
		regex='https?:\/\/oss-(.*?)\.aliyuncs\.com'
		if [[ "$endpoint" =~ $regex ]]; then
			region="${BASH_REMATCH[1]}"
			DP_log "Extract region from $endpoint-> $region"
		else
			DP_log "Failed to extract region from endpoint: $endpoint"
		fi
	elif [[ "$provider" == "TencentCOS" ]]; then
		regex='https?:\/\/cos\.(.*?)\.myqcloud\.com'
		if [[ "$endpoint" =~ $regex ]]; then
			region="${BASH_REMATCH[1]}"
			DP_log "Extract region from $endpoint-> $region"
		else
			DP_log "Failed to extract region from endpoint: $endpoint"
		fi
	elif [[ "$provider" == "Minio" || "$provider" == "RustFS" ]]; then
		export S3_FORCE_PATH_STYLE=true
	else
		echo "Unsupported provider: $provider"
	fi
  if [ "$region" = "=" ]; then
    region="us-east-1"
  fi
	export S3_ACCESS_KEY="${access_key_id}"
	export S3_SECRET_KEY="${secret_access_key}"
	export S3_REGION="${region}"
	export S3_ENDPOINT="${endpoint}"
	export S3_BUCKET="${bucket}"
	export S3_PART_SIZE="${chunk_size}"
	export S3_PATH="${DP_BACKUP_BASE_PATH}"
	export INIT_CLUSTER_NAME="${INIT_CLUSTER_NAME:-default}"
	export RESTORE_SCHEMA_ON_CLUSTER="${INIT_CLUSTER_NAME}"
	export CLICKHOUSE_HOST="${DP_DB_HOST}"
	export CLICKHOUSE_USERNAME="${CLICKHOUSE_ADMIN_USER}"
	export CLICKHOUSE_PASSWORD="${CLICKHOUSE_ADMIN_PASSWORD}"
	export CLICKHOUSE_PORT="${CLICKHOUSE_TCP_PORT:-${CLICKHOUSE_PORT:-9000}}"
	if [[ "${TLS_ENABLED:-false}" == "true" ]]; then
		export CLICKHOUSE_SECURE=true
		export CLICKHOUSE_TLS_CA="/etc/pki/tls/ca.pem"
		export CLICKHOUSE_TLS_CERT="/etc/pki/tls/cert.pem"
		export CLICKHOUSE_TLS_KEY="/etc/pki/tls/key.pem"
		export CLICKHOUSE_SKIP_VERIFY=true
	fi
	configure_clickhouse_backup_custom_storage_if_encrypted
	DP_log "Dynamic environment variables for clickhouse-backup have been set."
}

function ch_query() {
	local query="$1"
	local ch_port="${CLICKHOUSE_PORT:-9000}"
	local ch_args=(--user "${CLICKHOUSE_USERNAME}" --password "${CLICKHOUSE_PASSWORD}" --host "${CLICKHOUSE_HOST}" --port "$ch_port" --connect_timeout=5)
	if [[ "${CLICKHOUSE_SECURE:-false}" == "true" ]]; then
		ch_args+=(--secure --accept-invalid-certificate)
	fi
	clickhouse-client "${ch_args[@]}" --query "$query"
}

function download_backup() {
	local backup_name="$1"
	clickhouse-backup download "$backup_name" || {
		DP_error_log "Failed to download backup '$backup_name'"
		return 1
	}
	DP_log "Downloading backup '$backup_name' from remote storage..."
	return 0
}

function fetch_backup() {
	local backup_name=$1
	if clickhouse-backup list local | grep -q "$backup_name"; then
		DP_log "Local backup '$backup_name' found."
	else
		DP_log "Local backup '$backup_name' not found. Downloading..."
		download_backup "$backup_name" || {
			DP_error_log "Failed to download backup '$backup_name'. Exiting."
			exit 1
		}
		clickhouse-backup list local | grep -q "$backup_name" || {
			DP_error_log "Backup '$backup_name' not found after download. Exiting."
			exit 1
		}
	fi
	DP_log "Backup '$backup_name' is available locally."
}

function stage_required_backup_metadata() {
	local target_base_path="$1"
	shift
	local backup_name
	local metadata_file

	# clickhouse-backup expects incremental parents under the same S3_PATH.
	# KubeBlocks stores each Backup under its own path, so stage parent metadata only.
	export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
	for backup_name in "$@"; do
		[[ -z "$backup_name" ]] && continue
		metadata_file=$(mktemp) || {
			DP_error_log "Failed to create temporary metadata file"
			return 1
		}
		export DATASAFED_BACKEND_BASE_PATH="$DP_BACKUP_ROOT_PATH/$backup_name/$DP_TARGET_RELATIVE_PATH"
		if ! datasafed pull "$backup_name/metadata.json" "$metadata_file"; then
			rm -f "$metadata_file"
			DP_error_log "Failed to pull metadata for backup '$backup_name'"
			return 1
		fi
		export DATASAFED_BACKEND_BASE_PATH="$target_base_path"
		if ! datasafed push "$metadata_file" "$backup_name/metadata.json"; then
			rm -f "$metadata_file"
			DP_error_log "Failed to stage metadata for backup '$backup_name'"
			return 1
		fi
		rm -f "$metadata_file"
	done
}

function delete_backups_except() {
	local latest_backup=$1
	DP_log "delete backup except $latest_backup"
	backup_list=$(clickhouse-backup list local)
	echo "$backup_list" | awk '/local/ {print $1}' | while IFS= read -r backup_name; do
		if [ "$backup_name" != "$latest_backup" ]; then
			clickhouse-backup delete local "$backup_name" || {
				DP_error_log "Clickhouse-backup delete local backup $backup_name FAILED"
			}
		fi
	done
}

# Save backup size info for DP status reporting
function save_backup_size() {
	local shard_base_dir
	shard_base_dir=$(dirname "${DP_BACKUP_BASE_PATH}")
	export DATASAFED_BACKEND_BASE_PATH="$shard_base_dir"
	export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
	local backup_size
	backup_size=$(datasafed stat / | grep TotalSize | awk '{print $2}')
	DP_save_backup_status_info "$backup_size"
}

function detect_restore_mode() {
	local first_entry="${ALL_COMBINED_SHARDS_POD_FQDN_LIST%%,*}"
	local first_component="${first_entry%%:*}"
	if [[ -z "$first_component" ]]; then
		DP_error_log "Invalid ALL_COMBINED_SHARDS_POD_FQDN_LIST" >&2
		return 1
	fi

	if [[ -z "${CH_KEEPER_POD_FQDN_LIST:-}" ]]; then
		echo "standalone"
		return 0
	fi

	if [[ "$first_component" == "$first_entry" ]]; then
		first_component="${CURRENT_SHARD_COMPONENT_SHORT_NAME}"
	fi
	echo "cluster:$first_component"
}

# Marker table name used to coordinate the schema restore across shards.
# Keep one table per backup so a retry can detect a schema restore that was
# already completed by a previous attempt.
function get_restore_marker_table() {
	local backup_name="$1"
	echo "__restore_ready_$(echo "$backup_name" | tr '-' '_')__"
}

function restore_marker_exists() {
	local backup_name="$1"
	local schema_table
	schema_table=$(get_restore_marker_table "$backup_name")
	[[ "$(ch_query "EXISTS TABLE \`kubeblocks\`.\`${schema_table}\`")" == "1" ]]
}

# Restore the schema of the current shard from its own backup on every pod of
# the shard.
# The first shard restores the schema with ON CLUSTER, but that schema only
# contains the tables of the first shard's backup. Shards are allowed to have
# different schemas (e.g. tables created without ON CLUSTER), so every shard
# must restore its own schema as well.
# ON CLUSTER is explicitly disabled here: applying this shard's DDL to the whole
# cluster would drop and recreate the tables of the other shards.
function restore_current_shard_schema() {
	local backup_name="$1"
	local original_host="${CLICKHOUSE_HOST}"
	local on_cluster="${RESTORE_SCHEMA_ON_CLUSTER:-}"
	local shard_pod_list="${CLICKHOUSE_POD_FQDN_LIST:-${DP_DB_HOST}}"
	local shard_pods=()
	local pod

	unset RESTORE_SCHEMA_ON_CLUSTER
	IFS=',' read -r -a shard_pods <<<"$shard_pod_list"
	for pod in "${shard_pods[@]}"; do
		pod="${pod// /}"
		[[ -z "$pod" ]] && continue
		export CLICKHOUSE_HOST="$pod"
		DP_log "Restoring schema of backup '$backup_name' on shard pod ${pod}..."
		if ! clickhouse-backup restore_remote "$backup_name" --schema; then
			DP_error_log "Clickhouse-backup restore_remote --schema for shard pod $pod FAILED"
			export CLICKHOUSE_HOST="$original_host"
			[[ -n "$on_cluster" ]] && export RESTORE_SCHEMA_ON_CLUSTER="$on_cluster"
			return 1
		fi
	done

	export CLICKHOUSE_HOST="$original_host"
	[[ -n "$on_cluster" ]] && export RESTORE_SCHEMA_ON_CLUSTER="$on_cluster"
	return 0
}

# Restore schema and wait for sync across shards
function restore_schema_and_sync() {
	local backup_name="$1"
	local mode_info="$2"
	local schema_db="kubeblocks"
	local schema_table
	local timeout="${RESTORE_SCHEMA_READY_TIMEOUT_SECONDS:-1800}"
	local interval="${RESTORE_SCHEMA_READY_CHECK_INTERVAL_SECONDS:-5}"
	schema_table=$(get_restore_marker_table "$backup_name")

	# Determine if this pod should execute schema restore
	local should_restore_schema=false
	if [[ "$mode_info" == "standalone" ]]; then
		should_restore_schema=true
	else
		local first_component="${mode_info#cluster:}"
		[[ "${CURRENT_SHARD_COMPONENT_SHORT_NAME}" == "$first_component" ]] && should_restore_schema=true
	fi

	if [[ "$should_restore_schema" == "true" ]]; then
		# No-keeper restore: unset ON CLUSTER because distributed DDL requires Keeper/ZooKeeper.
		[[ "$mode_info" == "standalone" ]] && unset RESTORE_SCHEMA_ON_CLUSTER

		if [[ "$mode_info" != "standalone" ]] && restore_marker_exists "$backup_name"; then
			# A previous attempt already restored the cluster-wide schema. Restoring
			# it again would drop the data restored by that attempt.
			DP_log "Schema for backup '$backup_name' is already restored, skip schema restore."
		else
			local restore_args=(restore_remote "$backup_name" --schema)
			if [[ -n "${CH_KEEPER_POD_FQDN_LIST:-}" ]]; then
				export PATH="$PATH:${DP_DATASAFED_BIN_PATH:-}"
				export DATASAFED_BACKEND_BASE_PATH="${DP_BACKUP_BASE_PATH}/${DP_BACKUP_NAME}"
				if datasafed list -f / 2>/dev/null | grep -q "access.tar"; then
					restore_args+=(--rbac)
				else
					DP_log "Skip RBAC restore because no access.tar found in backup"
				fi
			else
				DP_log "Skip RBAC restore because ClickHouse keeper is not configured"
			fi
			clickhouse-backup "${restore_args[@]}" || {
				DP_error_log "Clickhouse-backup restore_remote backup $backup_name FAILED"
				return 1
			}
			# Cluster mode: create marker table for cross-shard coordination
			if [[ "$mode_info" != "standalone" ]]; then
				ch_query "CREATE DATABASE IF NOT EXISTS \`${schema_db}\` ON CLUSTER \`${INIT_CLUSTER_NAME}\`" || {
					DP_error_log "Failed to create database ${schema_db}"
					return 1
				}
				ch_query "CREATE TABLE IF NOT EXISTS \`${schema_db}\`.\`${schema_table}\` ON CLUSTER \`${INIT_CLUSTER_NAME}\` (shard String, finished_at DateTime, backup_name String) ENGINE=TinyLog" || {
					DP_error_log "Failed to create schema ready marker"
					return 1
				}
				ch_query "INSERT INTO \`${schema_db}\`.\`${schema_table}\` (shard, finished_at, backup_name) VALUES ('${CURRENT_SHARD_COMPONENT_SHORT_NAME}', now(), '${backup_name}')" || {
					DP_error_log "Failed to insert schema ready marker"
					return 1
				}
			fi
		fi
	else
		DP_log "Waiting for schema ready table on ${CLICKHOUSE_HOST}..."
		local start=$(date +%s)
		while true; do
			if restore_marker_exists "$backup_name"; then
				break
			fi
			local now=$(date +%s)
			if [[ $((now - start)) -ge $timeout ]]; then
				DP_error_log "Timeout waiting for schema ready table on ${CLICKHOUSE_HOST}"
				return 1
			fi
			sleep "$interval"
		done
		# The first shard only restored its own schema with ON CLUSTER. Restore
		# this shard's schema from its own backup before restoring its data.
		restore_current_shard_schema "$backup_name" || return 1
	fi
}

# Full restore: schema + data
function do_restore() {
	local backup_name="$1"
	local mode_info="$2"

	# Restore schema (the first shard restores the cluster-wide schema, every
	# shard restores its own schema)
	restore_schema_and_sync "$backup_name" "$mode_info" || return 1

	# Restore data
	clickhouse-backup restore_remote "$backup_name" --data || {
		DP_error_log "Clickhouse-backup restore_remote --data FAILED"
		return 1
	}
}
