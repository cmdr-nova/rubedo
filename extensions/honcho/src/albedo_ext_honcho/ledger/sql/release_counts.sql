-- albedo: columns outbox_parts:INTEGER,attempted_outbox_parts:INTEGER,discord_jobs:INTEGER,attempted_discord_jobs:INTEGER,clone_requests:INTEGER,backfill_bindings:INTEGER,blocked_bindings:INTEGER,retry_bindings:INTEGER,retry_discord_jobs:INTEGER
SELECT
  (SELECT COUNT(*) FROM honcho_outbox) AS outbox_parts,
  (SELECT COUNT(*) FROM honcho_outbox WHERE attempted != 0) AS attempted_outbox_parts,
  (SELECT COUNT(*) FROM honcho_discord_jobs) AS discord_jobs,
  (SELECT COUNT(*) FROM honcho_discord_jobs WHERE attempted != 0) AS attempted_discord_jobs,
  (SELECT COUNT(*) FROM honcho_forks WHERE state='requested') AS clone_requests,
  (SELECT COUNT(*) FROM honcho_bindings WHERE backfill_cursor >= 0 AND backfill_cursor < start_seq) AS backfill_bindings,
  (SELECT COUNT(*) FROM honcho_bindings WHERE blocked != '') AS blocked_bindings,
  (SELECT COUNT(*) FROM honcho_bindings WHERE next_attempt > @now) AS retry_bindings,
  (SELECT COUNT(*) FROM honcho_discord_jobs WHERE next_attempt > @now) AS retry_discord_jobs
