UPDATE kernel_outbox SET seq=-(seq+@delta) WHERE session=@session AND kernel=@kernel AND seq>=@start
