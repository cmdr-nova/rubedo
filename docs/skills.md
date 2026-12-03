# Skills and instructions

Give agents durable project instructions (`AGENTS.md`) and reusable skills
(`SKILL.md`) that can be invoked as slash commands or mentioned inline in chat.

Both `skills` and `instructions` are enabled by default.

## Instruction files

Albedo loads project-level and global instruction files into the agent's
context:

- Project instructions come from `AGENTS.md` and `CLAUDE.md` at the session
  workspace root, and Markdown files directly inside its `.agents` and `.albedo`
  directories. Discovery does not recursively scan nested project directories. A
  nested directory supplies its own root instructions when it becomes the
  session workspace.
- Global instructions come from Markdown files directly inside `~/.agents` and
  `~/.albedo`.
- Albedo adds its shipped instructions after project and global instructions.

The agent directories exclude `system.md` and `append_system.md` from this list.
See [instruction loading](../robot-docs/workspaces.md) for the host owner.

Open `/instructions` in the terminal or web client to inspect which instruction
files are active and toggle per-session defaults.

## Where skills are discovered

Albedo scans immediate child directories under these five roots in precedence
order:

1. `<workspace>/.albedo/skills`
2. `<workspace>/.agents/skills`
3. `$HOME/.albedo/skills`
4. `$HOME/.agents/skills`
5. Built-in skills shipped with Albedo

If two directories define the same skill name, the earlier root in that order
wins. For declarative Nix setups, `programs.albedo.skills` in
[home-manager](home-manager.md#install-skills) links skills into
`~/.albedo/skills`.

## Write a skill

Each skill lives in its own directory containing a `SKILL.md` file with YAML
frontmatter:

```markdown
---
name: release-notes
description: Summarize merged changes since the last tag.
---

Inspect commits since the latest tag and group user-visible changes by area.
```

- **`name`.** Use 1-64 lowercase ASCII letters, digits, and single separating
  hyphens matching the directory name, or omit the field to inherit the
  directory name.
- **`description`.** Provide 1-1,024 characters shown in the skill list and
  command menu.

Scripts, templates, and reference files placed beside `SKILL.md` belong to the
skill. Mention them in `SKILL.md` so the agent reads them when needed.

## Activate and reload skills

You or the agent can activate a skill in three ways:

- **Slash command.** Run `/skill-name` (with optional arguments) in the
  composer.
- **Inline mention.** Mention `$skill-name` in a message to activate that skill
  for the turn.
- **Automatic selection.** Every agent sees each skill's name and description
  and reads a skill when its description matches the task. A precise description
  helps the agent pick the right skill.

Activating a skill loads its instructions. It does not run bundled scripts or
grant new tools by itself.

Use `/skills` to enable or disable individual skills for a session. After adding
or editing skill files on disk, run `/reload session` in an existing session
without restarting the daemon.
