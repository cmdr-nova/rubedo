# Sources, licence, and adaptations

This skill adapts workflow and prompting guidance from:

- **OpenAI, `openai/skills`, imagegen** at commit
  `49f948faa9258a0c61caceaf225e179651397431`:
  - <https://github.com/openai/skills/blob/49f948faa9258a0c61caceaf225e179651397431/skills/.system/imagegen/SKILL.md>
  - <https://github.com/openai/skills/blob/49f948faa9258a0c61caceaf225e179651397431/skills/.system/imagegen/references/prompting.md>
  - Skill licence: Apache-2.0 (`LICENSE.txt` in that directory).
- **Anthropic, `anthropics/skills`, frontend-design** at commit
  `2c5958ecac7cee2b583967a2c4981d0f4a75c579`:
  - <https://github.com/anthropics/skills/blob/2c5958ecac7cee2b583967a2c4981d0f4a75c579/skills/frontend-design/SKILL.md>
  - Skill licence: Apache-2.0 (`LICENSE.txt` in that directory).

The Apache-2.0 licence is included as [LICENSE.txt](LICENSE.txt). Upstream
attribution is retained here; this adaptation is not an endorsement by either
source project.

## Changes for Albedo

- Replace Codex-native tool and API-key/CLI workflows with Albedo's existing
  provider-neutral Python binding; omit upstream scripts and model-specific
  controls.
- Retain raster-versus-code decisions, reference roles, prompt specificity, edit
  invariants, output inspection, targeted revisions, and non-destructive
  delivery.
- Adapt the subject-grounded design and self-critique principles, not
  frontend-specific typographic rules or a mandatory visual style.
- Add original illustration/game/artifact examples and conditional guidance
  against generic rendering defaults. User intent always wins; this is not a
  prohibition on glossy, photographic, anime, flat, textured, or cinematic work.
- Respect Albedo's generation bounds, explicit driver selection, authorization,
  and no-retry/no-fallback contract after an uncertain generation.

No upstream skill scripts are installed or executed. Reading this skill grants
no tools or permission to spend quota. The adaptation has not been validated by
a paid image-generation benchmark; visual quality must be reviewed on the actual
task.
