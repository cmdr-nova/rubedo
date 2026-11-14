{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/personas" = mkGleamPackage {dir = ./.;};
  };
}
