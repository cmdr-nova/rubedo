{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/github_copilot" = mkGleamPackage {dir = ./.;};
  };
}
