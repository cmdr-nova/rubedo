{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_anthropic" = mkGleamPackage {dir = ./.;};
  };
}
