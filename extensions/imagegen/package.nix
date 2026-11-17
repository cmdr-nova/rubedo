{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/imagegen" = mkGleamPackage {dir = ./.;};
  };
}
