DELETE FROM kernel_orphans WHERE CASE WHEN home IS NULL
          THEN substr(run_dir, 1, length(?1)) <> ?1 ELSE home <> ?2 END
