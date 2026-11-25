SELECT session AS session!, kernel AS kernel! FROM
          (SELECT session,kernel,run_dir,home FROM kernel_links
            UNION ALL SELECT session,kernel,run_dir,home FROM kernel_stages)
          WHERE CASE WHEN home IS NULL
            THEN instr(run_dir, '/.albedo-remote/run/') = 0 AND substr(run_dir, 1, length(?1)) <> ?1
            ELSE home <> ?2 END
