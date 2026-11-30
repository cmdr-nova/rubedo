# Text Albedo from Messages

Pair your phone with Albedo once, then text its assigned iMessage number. Each
incoming text goes to the same session. The assistant's final answer comes back
by default as a regular message in that conversation, not as a threaded reply.
The assistant can thread a reply under the text it answers when that makes the
conversation clearer, such as when it answers an earlier text. You can close the
terminal while the daemon runs. When the session picks up your text for a turn,
Albedo asks Photon to mark the conversation as read. You can see Read while the
answer is still in progress. Messages shows the assistant typing while it works
on your text or has an answer left to send.

Send a photo on its own or with a caption. Albedo passes the still image to the
paired model when it supports image input. On Linux and macOS, Albedo converts
iPhone HEIC photos to JPEG with the camera orientation applied to the pixels. If
conversion fails on Linux, resend the photo as JPEG or PNG.

## Check the pairing in Settings

Open **settings → extensions → Photon** in the terminal or web client. The
pairing shows the phone you send from and the session that receives its texts.
Set **automatic replies** to `thread` to reply under each incoming text or
`message` to send regular messages. Use the setup command on the daemon host to
change the pairing.

## Use an existing Photon line

If you already text a Photon number, point setup at a dotenv file containing
`PHOTON_PROJECT_ID` and `PHOTON_PROJECT_SECRET`. Use the phone number you text
from.

```sh
albedo photon setup --phone +15551234567 --env-file ./project.env
```

Albedo reads those two values and looks up the number already assigned to your
phone. It saves the pairing in your local Albedo home. If another app answers
texts on that line, turn off its responder when you switch over.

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

`State: ready` means the daemon has connected and established its initial replay
checkpoint. Older messages are skipped on the first pairing. After a restart,
the daemon catches up from its checkpoint using events still retained by Photon.

Only direct texts from the paired number reach the session. A prompt you enter
in the terminal or web client, or a scheduled prompt, stays in the session
transcript unless the assistant sends to Messages explicitly with `photon.send`.
For workings and the older hosted server configuration, see the
[Photon extension reference](../robot-docs/photon.md).
