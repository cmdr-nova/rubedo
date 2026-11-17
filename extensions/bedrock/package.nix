{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/bedrock" = mkGleamPackage {dir = ./.;};
  };
}
