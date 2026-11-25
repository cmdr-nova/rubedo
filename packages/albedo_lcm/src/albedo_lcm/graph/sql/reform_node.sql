UPDATE lcm_compaction_node
SET summary = @summary, cut_off = @cut_off, written_by = @written_by, voice = @voice
WHERE session = @session AND id = @id;
