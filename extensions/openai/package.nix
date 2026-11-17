{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/openai" = mkGleamPackage {dir = ./.;};
  };
}
