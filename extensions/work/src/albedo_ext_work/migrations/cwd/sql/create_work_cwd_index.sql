-- albedo: script
CREATE INDEX IF NOT EXISTS work_cwd_id ON work(cwd,id);
CREATE INDEX IF NOT EXISTS work_active_cwd_id ON work(cwd,id) WHERE status='active';
