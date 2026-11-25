INSERT INTO lcm_compaction_state(session, last_seq)
VALUES (@session, @last_seq)
ON CONFLICT (session) DO UPDATE
SET last_seq = excluded.last_seq;
