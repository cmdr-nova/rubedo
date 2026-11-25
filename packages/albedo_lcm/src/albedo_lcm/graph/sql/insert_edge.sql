-- albedo: binds child:INTEGER
INSERT INTO lcm_compaction_edge(child, parent, position)
VALUES (@child, @parent, @position);
