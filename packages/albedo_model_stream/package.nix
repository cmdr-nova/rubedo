{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_model_stream" = mkGleamPackage {dir = ./.;};
  };
}
