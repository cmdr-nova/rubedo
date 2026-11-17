{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/webhooks" = mkGleamPackage {dir = ./.;};
  };
}
