-- The secret column of every hook, a staged-secret reference or a legacy key,
-- with the marker that tells which.
SELECT id AS id!,secret,secret_ref FROM webhook_hooks
