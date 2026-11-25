INSERT INTO kernel_calls(kernel,call,reply_seq) VALUES(?,?,?) ON CONFLICT(kernel,call) DO UPDATE SET reply_seq=excluded.reply_seq
