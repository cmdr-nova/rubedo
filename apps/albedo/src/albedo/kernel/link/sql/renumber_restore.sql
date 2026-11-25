UPDATE kernel_outbox SET seq=-seq WHERE session=@session AND kernel=@kernel AND seq<0
