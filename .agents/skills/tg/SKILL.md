---
name: tg
description: Use the tg CLI for Tangled repositories, issues, pull requests and CI.
---

# Work with Tangled

Run `tg` in the target checkout. Check the repository and acting account before
writing. Consult `tg <command> --help` for syntax and use `--json` for
structured results. Issue and pull request keys are the final segments of their
`at://` URIs.

Follow the [publication rules](../../../AGENTS.md#commit-and-publish). Wait for
the authorized source commit to appear in Tangled's mirror. Use the human
contributor's own PR body. For forks, specify both repositories and the fetched
base branch. After a revision, use `tg pr update <key>` to append a patch round.

If a write loses its connection, check remote state before retrying. Inspect the
pipeline for the intended commit, since the latest default-branch pipeline can
belong to a different change.
