# Release background activity and CLI launcher fence

This extends the opt-in transport gate. It is still an inventory and partial
admission barrier, not a daemon-wide quiescence certificate.

## Background dispatcher

Set `ALBEDO_RELEASE_BACKGROUND_FILE` to a separate absolute operator-owned file
readable by the managed daemon. Unset or empty preserves ordinary behavior. As
with the transport gate, only exact `open\n` bytes accept new background work.
The owner changes the file by atomic replacement in the same root-owned
directory. Missing, invalid, or unreadable files pause new registry dispatch and
periodic sweeps.

The registry continues to process messages and observes already launched
scheduler, mail dispatcher, and maintenance workers without killing them. Mail
notifications are retained while paused; periodic dispatch resumes after the
owner reopens. This does not suppress events inside already running session
actors.

The authenticated status from the transport gate includes a `background` object,
or null when the registry cannot answer:

- `configured`, `accepting`: background pause policy.
- `scheduler_active`, `maintenance_active`: registry-owned worker slots.
- `mail_notification_pending`: a deferred notification.
- `loaded_workers`, `running_workers`: registry and turn-observation counts.
- `resumable_or_importing_sessions`: persisted model/tool/importing stages.
- `mail_recipients`, `queued_mail_rows`: waiting turn recipients and all waiting
  mail rows for saved sessions, respectively.

These are conservative observations, not a single atomic snapshot across every
session, extension, storage actor, or external process. Loaded idle workers may
still own kernels and jobs. Durable waiting rows may represent held inputs or
non-turn notifications. No row is discarded to make these counts zero. Missing
status or a nonzero count must never be treated as proof of quiescence. The
top-level `quiescence_proven` stays false.

Startup recovery, extensions, disconnected Python kernels, external tools,
streaming responses, side questions, transfer workers, and other detached
activity still require their own lifetime accounting. Pausing sweeps can also
leave idle workers loaded. The owner must not use this status as authority to
stop the daemon or discard activity.

## CLI launcher

All CLI local lifecycle mutations that use the existing launcher lock now check
for a file named `release-launch-blocked` in the daemon home. Any entry (even a
dangling symlink), or inability to inspect it, refuses acquisition. The check
runs before, during and after acquiring the lock. Ordinary attachment remains
unchanged. The owner creates the marker before acquiring the persistent
`launcher.lock` and holds that lock through the entire managed release. Do not
replace the lock inode.

Existing older clients honor the lock while it is held, but do not honor the
marker after the controller dies. This is cooperative coordination, not a
boundary against the daemon UID or root. The marker does not prevent a direct
invocation of the server, an alternate home, or an externally initiated systemd
or launchd restart; those need independent controls. The release controller must
keep promotion disabled until it can establish those controls and prove the full
operation barrier.

No production file, service, or release approval is changed by enabling these
source changes in CI.
