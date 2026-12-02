{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_questions" = mkGleamPackage {dir = ./.;};
  };
}
