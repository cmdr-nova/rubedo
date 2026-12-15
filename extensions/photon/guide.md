# Text Albedo from Messages

Pair your phone with Albedo once, then text its assigned iMessage number. Every
incoming text goes to the paired session. You can close the terminal while the
daemon runs.

By default, the assistant sends its final answer as a regular message in that
conversation. It can also thread a reply under an earlier text with
`photon.reply(..., thread=True)`. When the session picks up your text for a
turn, Albedo marks the conversation as read and shows a typing indicator while
it works or waits to finish sending.

If your model accepts images, you can send a photo alone or with a caption. On
Linux and macOS, Albedo converts photos, including iPhone HEIC images, to JPEG
with camera orientation applied. If conversion fails, resend the photo as JPEG
or PNG.

## Check the pairing in Settings

Open **Photon** under **extensions** in **settings** in the terminal or web
client. The panel shows the paired phone number and session. Set **automatic
replies** to `thread` to reply under each incoming text or `message` for regular
messages. Use the setup command on the daemon host to change the pairing.

## Use an existing Photon line

If you already text a Photon number, put `PHOTON_PROJECT_ID` and
`PHOTON_PROJECT_SECRET` in a dotenv file and pass it with the phone number you
text from:

```sh
albedo photon setup --phone +15551234567 --env-file ./project.env
```

Albedo looks up the number assigned to your phone and saves the pairing in your
local Albedo home. Turn off any previous responder on that line before
switching.

## Set up a new line

Run this command in the workspace where the agent should work. Configure a model
with `albedo login` first if you have not already.

```sh
albedo photon setup --phone +15551234567
```

Follow the printed device-login link and approve the code. Albedo creates a
Photon project, registers your phone, and prints the assigned number. If you
already have Spectrum project credentials, pass `PHOTON_PROJECT_ID` and
`PHOTON_PROJECT_SECRET` via `--env-file` or in the environment.

Setup creates a session on the first run and reuses the saved session on later
runs. Pass `--session ID` to pair an existing session. Setup enables `photon`
and reloads the paired session. The daemon must use a direct network route for
the `photon` service.

If Photon asks you to opt in, text the assigned number once from your paired
phone. Check readiness before your first question:

```sh
albedo photon status
```

`State: ready` means the daemon connected and recorded its initial replay
checkpoint. On first pairing, Albedo skips older messages. After a restart, the
daemon catches up from its checkpoint using events retained by Photon.

Only direct texts from the paired number reach the session. Prompts entered in
the terminal, web client, or schedules stay in the transcript unless the
assistant explicitly sends a message to Messages with `photon.send` or an
attachment (up to 25 MiB) with `photon.send_file` or `photon.reply_file`. See
the [Photon extension reference](README.md) for daemon internals and advanced
iMessage server configuration.
