# macOS Messages

The `macos-messages` extension is off by default and runs only on macOS. It lets
a session read conversations from your local Apple Messages database and send
messages as your signed-in Apple Messages account within explicit scopes.

## Grant macOS permissions

macOS protects both the Messages database and `Messages.app` automation.

1. **Full Disk Access** (required to read `~/Library/Messages/chat.db` and
   resolve contact names from `~/Library/Application Support/AddressBook`): open
   **System Settings -> Privacy & Security -> Full Disk Access** and enable the
   app running the Albedo daemon (your terminal, or `Albedo.app` when managed by
   Home Manager, see
   [macOS permissions and the app bundle](../../docs/home-manager.md#macos-permissions-and-the-app-bundle)).
2. **Automation** (required to send messages): the first time the plugin sends a
   message, macOS prompts for Automation permission to control `Messages.app`.
   You can manage it under **System Settings -> Privacy & Security ->
   Automation**.

## Configure read and send scopes

Enable `macos-messages` in `/extensions` globally or for one session. By
default, `readScope` is `allowlist` (empty) and `sendScope` is `disabled`, so
nothing can be read or sent until you configure scope in **settings ->
extensions -> macOS Messages** or in `$ALBEDO_HOME/extensions.json`:

```json
{
  "macos-messages": {
    "readScope": "allowlist",
    "sendScope": "allowlist",
    "allowRead": {
      "alice": "+15551234567",
      "family": "any;+;chat123456789"
    },
    "allowSend": {
      "alice": "+15551234567"
    },
    "maxMessages": 50,
    "maxSendsPerHour": 20
  }
}
```

- Adding a phone number or email to `allowRead` or `allowSend` grants access
  only to 1:1 chats with that contact. Group chats require their explicit chat
  GUID (for example `any;+;chat123456789` or `iMessage;+;chat123456789`).
- Set `readScope` to `direct` to read all 1:1 chats, or `all` to include group
  chats.
- Keep `sendScope` set to `disabled` for read-only use, or set it to `allowlist`
  to restrict outbound messages to named contacts.
- Check readiness at any time from the **status** row in settings or by asking
  the agent to call `await messages.status()`.
