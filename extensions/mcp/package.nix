{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/mcp" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/services/albedo_plugins/mcp.py ../../python/bindings/services/albedo_plugins/mcp_filters.py ../../python/albedo_plugins/mcp_schema.py ../../python/runtime/services/albedo_schema_check.py ../../python/runtime/services/mcp_stdio.py];
    };
  };
}
