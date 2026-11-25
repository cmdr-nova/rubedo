UPDATE lcm_pending_memory SET cut_off=1 WHERE summary LIKE '%' || @mark
