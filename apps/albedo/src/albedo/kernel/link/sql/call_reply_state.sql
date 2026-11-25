SELECT reply_seq, CAST(EXISTS(SELECT 1 FROM kernel_outbox o
  WHERE o.session=@session AND o.kernel=c.kernel AND o.seq=c.reply_seq) AS INTEGER) AS kept!
FROM kernel_calls c WHERE c.kernel=@kernel AND c.call=@call;
