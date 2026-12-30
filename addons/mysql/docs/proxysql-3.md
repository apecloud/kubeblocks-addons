# Trying ProxySQL 3.0.11

The default addon still offers only 2.4.4. To register an additional release,
set `image.proxySQL3011` to a complete, verified 3.0.11 image reference
(tag or sha256 digest). The registry is part of this value. A digest pins
bytes, not a version: verify the binary separately.

Pin `serviceVersion: "2.4.4"` explicitly on existing proxy components before
adding a release. The definition's serviceVersion remains unchanged, but
controllers may resolve an unspecified version to the latest compatible
release. Select `serviceVersion: "3.0.11"` on a disposable proxy component.

The image must accept the chart's entry script as its argument, provide
Bash, sed, a compatible mysql CLI and proxysql on PATH, and allow writing
/proxysql.cnf and /var/lib/proxysql. Verify the CLI supports the configured
backend TLS policy and local admin authentication. Do not assume that an
arbitrary image with the right tag implements that contract.

Check cold start, restart, runtime rules, writer changes and shutdown.
Test rollback with clean proxy state before deployment. Switch components
back to 2.4.4 before dropping the mapping. Do not share an upgraded ProxySQL
configuration database with the old release.
