{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/personas" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/session/albedo_plugins/personas.py ../../python/runtime/wire/albedo_prompt_values.py];
    };
  };
}
