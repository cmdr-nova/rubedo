{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/google_ai_studio" = mkGleamPackage {dir = ./.;};
  };
}
