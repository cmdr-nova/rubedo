-- albedo: binds pid:INTEGER?, pgid:INTEGER?, leader:TEXT?, epoch:INTEGER
UPDATE kernel_records
SET pid = @pid, pgid = @pgid, leader = @leader, epoch = @epoch
WHERE kernel = @kernel;
