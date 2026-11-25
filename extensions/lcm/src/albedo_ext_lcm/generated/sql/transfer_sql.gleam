/// Generated from src/albedo_ext_lcm/transfer/sql/edge_scope.sql
pub const edge_scope =
  "child IN (SELECT id FROM lcm_compaction_node WHERE session IN (SELECT id FROM transfer_scope))"
