# albedo_ext_mail

`albedo_ext_mail` sends letters and tracks unanswered requests between sessions.

- [`extension`](src/albedo_ext_mail.gleam) returns the extension declaration.
- The [Python binding](../../python/albedo_plugins/mail.py) exposes
  `mail.submit`, `mail.request`, and `mail.open`. The host derives the sender
  from the calling session.
- [`extension.gleam`](src/albedo_ext_mail/extension.gleam) contributes `/queue`,
  its client operation, and the Python host route.
- [`queue`](src/albedo_ext_mail/queue.gleam) exposes queued input through the
  extension HTTP service. Delivery uses the host's inbox and letter
  capabilities.

See [the inbox reference](../../robot-docs/inbox.md).
