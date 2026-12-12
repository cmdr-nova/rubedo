{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/agents" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/agents.py ../../python/albedo_plugins/prompts.py ../../python/albedo_prompt_values.py ../../python/albedo_worktree.py ../../apps/albedo/priv/skills/orchestrating-agents];
    };
  };
}
