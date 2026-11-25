UPDATE lcm_compaction_node SET cut_off=1 WHERE summary LIKE '%' || @mark
