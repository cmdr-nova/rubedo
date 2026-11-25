-- returns: SampleRow
SELECT id, account, provider, plan, limit_id, label, used_percent,
       window_label, window_seconds, resets_at, scope, status, error, observed_at, source
FROM quota_sample
WHERE account = @account AND provider = @provider AND limit_id = @limit_id AND observed_at >= @since AND id < @before
ORDER BY id DESC LIMIT @page_size;
