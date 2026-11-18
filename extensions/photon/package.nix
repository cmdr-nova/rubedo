{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/photon" = mkGleamPackage {dir = ./.;};
  };
}
