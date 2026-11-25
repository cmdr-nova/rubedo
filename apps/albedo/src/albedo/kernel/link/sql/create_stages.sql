-- albedo: script
CREATE TABLE IF NOT EXISTS kernel_stages (
      session TEXT PRIMARY KEY, kernel TEXT NOT NULL UNIQUE, token TEXT NOT NULL,
      run_dir TEXT NOT NULL, cwd TEXT NOT NULL, modules TEXT NOT NULL,
      pid INTEGER, pgid INTEGER, leader TEXT, epoch INTEGER NOT NULL DEFAULT 0,
      out_seq INTEGER NOT NULL DEFAULT 0, groups TEXT NOT NULL DEFAULT '{}',
      ready INTEGER NOT NULL DEFAULT 0);
