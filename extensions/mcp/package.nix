{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/mcp" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/mcp.py ../../python/albedo_plugins/mcp_filters.py ../../python/mcp_stdio.py];
    };
  };
}
