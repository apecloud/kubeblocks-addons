# RustFS Addon

The companion `addons-cluster/rustfs` chart creates 4 replicas and sets
`serviceVersion` to `1.1.0` by default. Pass `--set version=1.0.7` to select
1.0.7, or `--set-string version=""` to omit the field and let KubeBlocks
resolve the version from compatible releases. Check the resolved version
and images in the Component and Pods.

The runtime and role probe use `docker.io/rustfs/rustfs:1.1.0` or
`docker.io/rustfs/rustfs:1.0.7` according to the selected release.
Both use `docker.io/apecloud/kubeblocks-tools:1.0.0` for initialization.

## KubeBlocks compatibility

This addon requires KubeBlocks 1.2 or later and uses `passwordConfig` for
root password generation. The development charts retain versions 0.1.2
(addon) and 0.1.1 (cluster) until release. The new service version and
variables are immutable. Test only in an isolated environment without an
existing `rustfs-0.1.2` ComponentDefinition. Changing namespaces is insufficient.

Support for 1.0.0-beta.10 has been removed. Keep the old package and its
shared ComponentVersion and scripts in place while migrating data via S3
to a separate installation. In-place upgrades from beta are unsupported.
Before upgrading 1.0.7 to 1.1.0, verify that all existing pools have the
same actual stripe width and effective parity. Switching ComponentDefinitions
also requires KubeBlocks support for recreating RoleBindings.

## Scaling Boundary

The ComponentDefinition accepts 1 through 32 replicas, but RustFS distributed
erasure-coding pools do not support removing nodes. Scale-in is rejected by the
`memberLeave` action to avoid data loss. Do not interpret `minReplicas: 1` as
scale-in support.

Each replica adds one drive. A single drive is valid only in standalone
mode. Each expansion adds a pool of at least two drives. Keep
`RUSTFS_ERASURE_SET_DRIVE_COUNT`, `RUSTFS_STORAGE_CLASS_STANDARD` and
`RUSTFS_STORAGE_CLASS_RRS` unchanged after initialization. An explicit
set width must divide each pool.

Both storage classes use `EC:<parity>` with a non-negative integer.
In each pool, neither parity may exceed half the set width, rounded down.
When both are positive, STANDARD must be at least RRS. An empty RRS or
an unset RRS without custom configuration defaults to 0 for a single
drive and 1 otherwise. Explicit `EC:0` stays zero.

- With automatic layout, 1.0.7 chooses widths independently. Growing from
  4 to 6 replicas adds a two-drive pool. Growing from 4 to 12 adds one
  eight-drive set.
- In 1.1.0 the added drives must form whole sets of the first pool's width.
  From 4 replicas, 8 and 12 work (one or two more four-drive sets), while
  6 and 10 fail.

With STANDARD or RRS set to `EC:2`, both versions reject expansion from
4 to 6 because the new two-drive pool allows only one parity drive.

Rejected layouts leave the shared history unchanged. Existing Pods can
restart with the committed history. New Pods fail during init if an
expansion is rejected or the first pool is invalid. Check the init logs
with `kubectl logs <pod> -c init`. RustFS performs final configuration validation.
