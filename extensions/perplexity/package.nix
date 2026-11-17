{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/perplexity" = mkGleamPackage {dir = ./.;};
  };
}
