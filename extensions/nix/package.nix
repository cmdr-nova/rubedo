{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/nix" = mkGleamPackage {dir = ./.;};
  };
}
