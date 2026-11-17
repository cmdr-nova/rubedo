{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/colab" = mkGleamPackage {dir = ./.;};
  };
}
