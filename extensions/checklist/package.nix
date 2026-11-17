{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/checklist" = mkGleamPackage {dir = ./.;};
  };
}
