-- albedo: script
CREATE VIEW IF NOT EXISTS kernel_records AS
      SELECT session,kernel,token,run_dir,cwd,modules,pid,pgid,leader,epoch,out_seq,groups FROM kernel_links
      UNION ALL
      SELECT session,kernel,token,run_dir,cwd,modules,pid,pgid,leader,epoch,out_seq,groups FROM kernel_stages;
    CREATE TRIGGER IF NOT EXISTS kernel_records_update INSTEAD OF UPDATE ON kernel_records BEGIN
      UPDATE kernel_links SET pid=NEW.pid,pgid=NEW.pgid,leader=NEW.leader,epoch=NEW.epoch,out_seq=NEW.out_seq,groups=NEW.groups WHERE kernel=OLD.kernel;
      UPDATE kernel_stages SET pid=NEW.pid,pgid=NEW.pgid,leader=NEW.leader,epoch=NEW.epoch,out_seq=NEW.out_seq,groups=NEW.groups WHERE kernel=OLD.kernel;
    END;
    INSERT OR IGNORE INTO kernel_links(session,kernel,token,run_dir,cwd,modules,pid,pgid,leader,epoch,out_seq,groups,home)
      SELECT session,kernel,token,run_dir,cwd,modules,pid,pgid,leader,epoch,out_seq,groups,home FROM kernel_stages
      WHERE ready=1 AND NOT EXISTS(SELECT 1 FROM kernel_links WHERE kernel_links.session=kernel_stages.session);
    DELETE FROM kernel_stages WHERE EXISTS(SELECT 1 FROM kernel_links WHERE kernel_links.kernel=kernel_stages.kernel);
