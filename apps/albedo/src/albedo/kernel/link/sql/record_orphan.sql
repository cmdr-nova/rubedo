INSERT OR IGNORE INTO kernel_orphans(kernel,session,run_dir,cwd,pid,pgid,leader,groups,home,orphaned_at)
    SELECT kernel,session,run_dir,cwd,pid,pgid,leader,groups,home,? FROM kernel_links
    WHERE session=? AND kernel=?
