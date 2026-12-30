# Optional MySQL MGR text log rotation

For new MGR 8.0 and 8.4 definitions only. Default off. Build and review
the image in this directory with a MySQL client compatible with the server.
Set `mgrLogRotation.image` to your pinned image and `mgrLogRotation.enabled`
to true on the addon. Do not enable on an existing immutable definition.

- The sidecar mounts only the data volume's log subdirectory and its
  configuration. It must run as the MySQL file owner with a writable log
  directory. Confirm UID, group, subPath creation and permissions on a
  disposable volume first. Do not run another rotator on these files.
- The addon provisions the dedicated kblogrotate account with RELOAD.
  Reserve that name; check account reconciliation and credential rotation.
  The client uses the local TCP listener. Credentials are not CLI arguments.
- Defaults: check every 60 seconds, general 128 MiB / 3 archives,
  error and slow 64 MiB / 2 archives each. Adjust intervalSeconds and
  each stream's sizeMiB and archives under mgrLogRotation. This does not
  enable disabled logging, rotate binlogs, or enforce a hard disk limit.
- Rotation renames files, creates replacements and requests a targeted
  reopen. Compression is delayed by one cycle. If reopening fails the
  server may keep writing to the renamed file. A pending marker blocks
  the next pass until reopening succeeds. Recover access and monitor free
  space; do not delete a file still in use. Check .rotation/last-error,
  .rotation/last-success and pending markers under the log directory.
  A successful pass may have had no files large enough to rotate.

Test under write load, failed admin connections, restarts and low free
space. Verify continuity of the collected logs and group membership.
Before disabling, resolve outstanding markers and check for open archives.
Retire unused account grants through your normal account lifecycle.
