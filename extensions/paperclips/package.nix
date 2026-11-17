{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/paperclips" = mkGleamPackage {dir = ./.;};
  };
}
