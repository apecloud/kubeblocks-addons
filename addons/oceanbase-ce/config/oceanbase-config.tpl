{{- $phy_memory := getContainerMemory ( index $.podSpec.containers 0 ) }}
{{- $phy_cpu := getContainerCPU ( index $.podSpec.containers 0 ) }}
cpu_count={{$phy_cpu}}
{{- $phy_memory_gb := div $phy_memory 1073741824 | int }}
memory_limit={{- printf "%dG" $phy_memory_gb }}
system_memory=1G
__min_full_resource_pool_memory=1073741824
{{- $data_disk_size := getComponentPVCSizeByName $.component "data-file" }}
{{- $log_disk_size := getComponentPVCSizeByName $.component "data-log" }}
{{- $data_disk_size_gb := div $data_disk_size 1073741824 | int }}
{{- $log_disk_size_gb := div $log_disk_size 1073741824 | int }}
{{- /* Leave 10% for filesystem overhead and 4 GiB for slog on data-file. */}}
{{- $data_budget_gb := sub (div (mul $data_disk_size_gb 90) 100) 4 }}
{{- /* Cap at 85% of the PVC. Zero would auto-size against the entire hostPath filesystem. */}}
{{- $data_disk_size_gb := max 1 (min (div (mul $data_disk_size_gb 85) 100) $data_budget_gb) | int }}
{{- $log_disk_size_gb := round ( mulf $log_disk_size_gb 0.85 ) 0 | int }}
datafile_size={{- printf "%dG" $data_disk_size_gb }}
log_disk_size={{- printf "%dG" $log_disk_size_gb }}
net_thread_count=2
stack_size=512K
cache_wash_threshold=1G
schema_history_expire_time=1d