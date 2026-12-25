-- albedo: columns due_jobs:INTEGER,future_jobs:INTEGER
SELECT (SELECT COUNT(*) FROM schedules WHERE next_at<=@now) AS due_jobs,
       (SELECT COUNT(*) FROM schedules WHERE next_at>@now) AS future_jobs
