{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/personas" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/personas.py ../../python/albedo_prompt_values.py];
    };
  };
}
