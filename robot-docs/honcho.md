# Honcho

The [Honcho extension](../extensions/honcho/src/albedo_ext_honcho.gleam)
delivers enrolled conversations to the configured Honcho workspace. Albedo
installs the extension with its default selection off.

## Configure the destination

Set the `honcho` section in `extensions.json` to identify the destination. Use
the same human peer across conversations that should share memories. The
assistant peer must have a different ID. Set `endpoint` to the base URL of a
self-hosted server to use it in place of the default hosted endpoint.

```json
{
  "enabled": { "honcho": true },
  "honcho": {
    "workspace": "my-workspace",
    "humanPeer": "aly",
    "assistantPeer": "albedo"
  }
}
```

Store the bearer key under `honcho.apiKey` in `creds.json`. The extension reads
the key when making a request. The
[configuration module](../extensions/honcho/src/albedo_ext_honcho/config.gleam)
owns field validation. See [settings](settings.md) for daemon settings and
credentials.

## Enroll a session

Configure the destination, choose Honcho explicitly in the session's extension
selection, and reload the session to allow export. When that composition enters
service, Albedo binds a remote session and records the current end of the
transcript. Subsequent committed human and assistant messages are eligible for
delivery. Reverting the session to inherited selection or disabling Honcho
revokes enrollment. Re-enabling starts at the new transcript boundary.

## Delivery and recovery

The [worker](../extensions/honcho/src/albedo_ext_honcho/worker.gleam) wakes at
turn start, turn end, and daemon startup. It reads committed conversation text
in pages and saves each eligible message and its scan position in one
transaction. Each part carries its original timestamp when known and a source
key for receipt lookup. Long messages split at 25,000 Unicode scalars.

A temporary failure schedules another attempt. If a connection breaks during
delivery, the worker searches Honcho for a receipt with the same source key.
Delivery waits until the receipt appears. A destination change pauses delivery.
To start at a new destination, disable Honcho for the session, reload it, then
explicitly enable it and reload again.

A fork starts a fresh remote session. Rewinding drops unsent parts beyond the
retained position. Deletion removes the local binding and queued data. Moving a
session stops the source daemon's delivery and leaves the imported session
unenrolled.

## Related pages

- [Outbound network routes](network.md)
- [Extensions](extensions.md)
- [All topics](README.md)
