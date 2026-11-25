/// Generated from src/albedo/kernel/transfer/sql/cell_scope.sql
pub const cell_scope =
  "id IN (SELECT id FROM cells WHERE session IN (SELECT id FROM transfer_scope))"

/// Generated from src/albedo/kernel/transfer/sql/scoped_kernels_scope.sql
pub const scoped_kernels_scope =
  "kernel IN (SELECT kernel FROM kernel_links WHERE session IN (SELECT id FROM transfer_scope) UNION SELECT kernel FROM kernel_stages WHERE session IN (SELECT id FROM transfer_scope) UNION SELECT kernel FROM kernel_outbox WHERE session IN (SELECT id FROM transfer_scope) UNION SELECT kernel FROM kernel_orphans WHERE session IN (SELECT id FROM transfer_scope))"
