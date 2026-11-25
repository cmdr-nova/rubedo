-- albedo: add-columns
ALTER TABLE kernel_links ADD COLUMN groups TEXT NOT NULL DEFAULT '{}';
ALTER TABLE kernel_links ADD COLUMN home TEXT;
