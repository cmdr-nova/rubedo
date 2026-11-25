INSERT INTO lcm_compaction_node(
  session, depth, first_seq, last_seq, summary, cut_off, written_by, voice
)
VALUES (
  @session, @depth, @first_seq, @last_seq, @summary, @cut_off, @written_by, @voice
)
RETURNING id;
