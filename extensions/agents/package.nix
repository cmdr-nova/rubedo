{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/agents" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/session/albedo_plugins/agents.py ../../python/bindings/session/albedo_plugins/prompts.py ../../python/runtime/wire/albedo_prompt_values.py ../../python/runtime/process/albedo_worktree.py ../../apps/albedo/priv/skills/orchestrating-agents];
    };
  };
}
