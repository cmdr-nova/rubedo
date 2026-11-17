{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_gemini" = mkGleamPackage {dir = ./.;};
  };
}
