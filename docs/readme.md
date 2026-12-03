# Documentation

Start with the [project README](../README.md) for installation and basic usage.

## Use Albedo

- [Install](install.md): with Nix or from source, then the first run.
- [Web client](web.md): open the canvas in a browser and reach it from your
  other devices.
- [iMessage](../extensions/photon/guide.md): text a session through Photon.
- [Discord](../extensions/discord/guide.md): connect a Discord bot, configure
  channels and mentions, and manage DM requests.
- [Webhooks](../extensions/webhooks/guide.md): accept signed HTTP webhooks,
  verify signatures, and rotate secrets.
- [Skills and instructions](skills.md): write `SKILL.md` skills, load
  `AGENTS.md` instructions, and invoke `/skill` commands.
- [MCP servers](../extensions/mcp/guide.md): configure stdio and HTTP MCP
  servers, environment references, and OAuth.
- [Agents, worktrees, and workflows](agents-and-worktrees.md): have agents work
  in parallel, isolate `jj` and `git` checkouts, share `/work`, and schedule
  prompts.
- [Model tools](model-tools.md) lists tool schemas, Python binding instructions,
  and model-callable commands by extension.
- [Artifacts](../extensions/artifacts/guide.md): build versioned interactive
  HTML apps beside chat.
- [Remote kernels](remote-kernels.md): run an agent's commands and files on
  another machine over SSH while Albedo stays on yours.
- [Remote, Colab, browser, and desktop](tools-and-environments.md): work on SSH
  hosts, Colab GPUs, web pages, and desktop apps.

## Operate the daemon

- [Daemon attachment and local startup](daemon-lifecycle.md): discovery,
  startup, restart, and login services.
- [Manage Albedo with home-manager](home-manager.md): declarative installation
  and user services.

## Contribute to Albedo

- [Repository instructions](../AGENTS.md): tools, tests, UI review, and
  contribution workflow.
- [Change Albedo](../robot-docs/contributing.md): ownership, lifecycle, storage,
  and provider rules.
- [Robot documentation](../robot-docs/README.md): subsystem behavior and links
  to its implementation.
- [Write an extension](extensions.md): a worked Gleam example with tables, a
  Python binding, a command, a hook, moves, and cleanup, plus settings, host
  routes, and resource ownership.
- [Extension API reference](extension-api.md): public SDK function documentation
  and the generated signature and type reference.

## Develop API clients

- [OpenAPI contract](openapi.yaml): request, response, and stream shapes.
- [HTTP API behavior](http-api-design.md): shared HTTP rules, settings, history,
  discovery, and runtime changes.
- [Session lifecycle and recovery](http-sessions.md): creation, durable input,
  cancellation, shell commands, and side questions.
- [HTTP streams and recovery](http-streams.md): session replay, reset, progress,
  collection invalidation, and overflow.
- [Extension HTTP behavior](http-extensions.md): workspace scope, permissions,
  notifications, and one-time secrets.
- [API architecture](http-api-architecture.md): state ownership and persistence
  boundaries.
- [Change the HTTP API](contributing-api.md): contract ownership, implementation
  rules, and validation.
- [Client API ownership](client-api.md): named operations, typed results, and
  transport recovery.

## Read the generated API reference

Run `python3 scripts/api-reference.py` from the repository root, then open
`docs/api-reference.html` in a browser. The
[generator](../scripts/api-reference.py) embeds the current contract and pins
the Scalar version. Viewing the page requires JavaScript and access to its CDN.
The generated HTML is ignored by Git.

- [HTTP workflows](http-api-workflows.md): create, submit, watch, edit, and
  recover.
- Generated references cover the [client](api-client.gen.md) API, the
  [extension](api-extension.gen.md) API,
  [transfer](api-internal-transfer.gen.md), and the
  [pairing process](api-internal-companion.gen.md) API.
