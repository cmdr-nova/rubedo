UPDATE wrapped_snapshots SET job_started_at = NULL WHERE job_started_at IS NOT NULL;
