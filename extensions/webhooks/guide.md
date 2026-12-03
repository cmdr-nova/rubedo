# Webhooks

Accept signed HTTP webhooks from external services and deliver their payloads to
a persistent session.

The `webhooks` extension is off by default. Enable `webhooks` globally in
`/extensions` before creating a hook. The webhook pages and delivery URLs exist
only while it is enabled globally, so enabling it for a single session is not
enough. To stop deliveries to one session, disable `webhooks` for that session.
Its hooks then refuse deliveries with `404` until you enable it again.

## Create a webhook

Open `/webhooks` in the terminal or web client and create a hook for a session
with these settings:

- **Name.** Choose a name that is unique within the session.
- **Secret.** Leave this blank to generate a secret automatically. Albedo
  displays the secret once on creation or rotation.
- **Signature header and prefix.** By default, these use `x-albedo-signature`
  and `sha256=`.

Each hook shows its delivery URL after creation. Because the webhook listener
binds a loopback port on daemon startup, read the current URL from `/webhooks`
instead of hardcoding the port across restarts.

## Send signed deliveries

Callers `POST` to the hook's delivery URL with a body of at most 64 KiB and an
HMAC-SHA256 hex signature of the raw body:

```sh
sig=$(openssl dgst -sha256 -hmac "$WEBHOOK_SECRET" -hex body.json | awk '{print $NF}')
curl -X POST "$WEBHOOK_URL" \
  -H "x-albedo-signature: sha256=$sig" \
  -H "x-albedo-event-id: evt-123" \
  --data-binary @body.json
```

Accepted requests return `202` with `{"delivery_id": "..."}` and enqueue the
delivery in the session's inbox. Deliveries follow these rules:

- **Event deduplication.** `x-albedo-event-id` is optional (1-128 bytes, no
  newlines). Repeating an event ID with the same body deduplicates the delivery,
  while reusing an ID with a different body returns `409` (`event_conflict`).
- **Turn delivery.** Deliveries arrive after the current turn ends and include a
  preview of up to 4,000 characters. The agent can read the full stored payload
  with `webhooks.delivery(id)`.
- **Untrusted source.** Albedo marks received payloads as external data, not
  instructions from you.

## Tell the agent what hooks are for

Explain what incoming hooks mean in the session that owns them:

> I hooked CI up to you. When a run on main fails, look at what broke and tell
> me what happened. Ignore green runs.

> Keep a short log of version and timestamp in `deploys.md` whenever the deploy
> hook fires.

## Rotate secrets and agent management

Use `/webhooks` to enable or disable a hook, inspect deliveries, or rotate its
signing secret. A rotation that fails leaves the old secret working.

Signing secrets are kept locally in `creds.json` and are not copied when a
session moves to another daemon. Hooks arrive turned off. A hook moved from a
daemon running an older Albedo can arrive turned on, but it still refuses every
delivery. The move checklist lists each hook, and the destination's move report
names each with its id. After the move completes, rotate each hook's secret on
the destination daemon (`POST /extensions/webhooks/hooks/{id}/secret` or
`/webhooks` rotate) and turn it on if it is off. The hook refuses deliveries
until you do. While the move is still importing, the destination refuses to
create or rotate the session's hooks.

By default, only a human can create, edit, rotate, enable, disable, or delete
hooks. Turn on **agent management** for a session on `/webhooks` to let the
agent manage its own hooks. Agents can always list hooks and read deliveries. In
Python, a hook from `await webhooks.list()` exposes `intake_url`,
`signature_header`, and `signature_prefix`.

See the [Webhooks extension reference](README.md) for storage and transfer
details.
