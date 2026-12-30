# ProxySQL writer readiness

Set `proxyWriterProbe=true` on the MySQL addon to opt in for a **new** definition.
The default is off. This changes the shared proxy definition. The probe
requires Bash, a compatible mysql CLI, Linux procfs and the chart's standard
ports, hostnames and non-TLS backend. Do not use this as liveness.

The probe checks the 6033 listener and local admin routing state. For MGR it
requires exactly one online writer, verifies that server with the monitor
account, then checks the writer again. It checks the rule destination, not a
specific digest pattern. A configured non-MGR replication hostgroup skips the
MGR test. An unconfigured proxy fails readiness.

Budget up to two local admin connections and one backend connection per
probe. Three failures at ten-second intervals can remove **both** proxies
from Service endpoints, including for reads. This does not prove quorum,
DNS freshness inside ProxySQL or ability to commit. Before rollout test
startup and failover with two proxies, monitoring reads, writes and endpoints
independently. Leave disabled if clients need reads during a writer outage.
