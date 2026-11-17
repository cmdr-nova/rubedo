{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/mistral" = mkGleamPackage {dir = ./.;};
  };
}
