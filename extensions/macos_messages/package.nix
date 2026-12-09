{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/macos_messages" = mkGleamPackage {dir = ./.;};
  };
}
