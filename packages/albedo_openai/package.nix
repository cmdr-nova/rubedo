{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_openai" = mkGleamPackage {dir = ./.;};
  };
}
