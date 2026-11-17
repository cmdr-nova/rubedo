{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/anthropic_api" = mkGleamPackage {dir = ./.;};
  };
}
