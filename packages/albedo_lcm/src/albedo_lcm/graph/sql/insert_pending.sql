INSERT INTO lcm_pending_memory(
  session, first_seq, last_seq, summary, cut_off, written_by
)
VALUES (
  @session, @first_seq, @last_seq, @summary, @cut_off, @written_by
);
