# Optional ProxySQL event logs

Disabled by default. Enabling `proxyEventLog.enabled` records **all queries**,
which may contain sensitive data. Review access controls, legal retention
and query overhead first. This is addon-wide, not a per-user switch. Use a
new definition. Leave console logging unchanged.

Supply a dedicated writable volume named `proxy-logs` per proxy replica. For
persistence, add this under the proxy component of the Cluster before use:

```yaml
volumeClaimTemplates:
  - name: proxy-logs
    spec:
      accessModes: [ReadWriteOnce]
      resources:
        requests:
          storage: 5Gi
```

Only /var/log/proxysql is mounted; the configuration database is separate.
The proxy creates numbered JSON segments (100 MiB by default, configurable
via `proxyEventLog.maxBytes`). The Python sidecar checks once a minute and
keeps the highest raw segment plus `proxyEventLog.archives` compressed files
(default 9). Use a reviewed, pinned `proxyEventLog.cleanerImage` with Python
3.10+ on Linux. The filesystem must support advisory locks and hard links.

One writer per volume, monotonically increasing segment numbers and no
external rotator are required. Never prepopulate this directory. A conflicting
archive causes cleanup to stop: reconcile the files offline. Monitor errors
and free space; leave room for bursts and compression. This is not a quota.
Before disabling, check log collection and the PVC retention policy.
Turning the option off does not erase retained files.
