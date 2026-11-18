# Text Albedo from Messages

Pair your phone with Albedo once, then text its assigned iMessage number. Each
incoming text goes to the same session. The assistant's final answer comes back
as a regular message in that conversation. You can close the terminal while the
daemon runs.

## Use your Hermes line

If Hermes already has a working Photon line, use its Spectrum project with
Albedo. Replace the example phone number with the number you text from.

```sh
albedo photon setup --phone +15551234567 --from-hermes ~/.hermes/.env
```

Albedo reads the two Photon project credentials and looks up your existing
assigned line. It saves its own pairing in the local Albedo home. Disable
Hermes's Photon gateway for that line when you switch over so the two agents
don't answer the same text. Use a separate project if you want both agents
running independently.

## Set up a new line

Run this in the workspace where you want the agent to work. Configure a model
with `albedo login` first if you haven't already.

```sh
albedo photon setup --phone +15551234567
```

Follow the printed device-login link and approve the code. Albedo creates a
Photon project, registers your phone, and prints the assigned number. If you
already have Spectrum project credentials, you can instead provide
`PHOTON_PROJECT_ID` and `PHOTON_PROJECT_SECRET` to the setup command.

Setup creates a session on the first run and reuses the saved session on later
runs. Add `--session ID` to pair an existing session. The command enables the
extension and reloads the paired session. The daemon must use a direct network
route for the `photon` service.

If Photon asks you to opt in, text the assigned number once from your paired
phone. Check the line before sending your first question:

```sh
albedo photon status
```

**Ready** means the daemon has connected and established its initial replay
checkpoint. Older messages are skipped on the first pairing. After a restart,
the daemon catches up from its checkpoint using events still retained by Photon.

Only direct texts from the paired number reach the session. A prompt you enter
in the terminal or web client stays there. For workings and the older hosted
server configuration, see the
[Photon extension reference](../robot-docs/photon.md).
