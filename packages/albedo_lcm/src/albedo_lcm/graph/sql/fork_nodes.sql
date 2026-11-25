-- returns: VoicedNodeRow
SELECT id, depth, first_seq, last_seq, summary, cut_off, written_by, voice
FROM lcm_compaction_node
WHERE session = @session AND last_seq <= @checkpoint
ORDER BY id;
