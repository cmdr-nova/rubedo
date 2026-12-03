# Webhooks

Accept signed HTTP webhooks from external services and deliver their payloads to
a persistent session.

The `webhooks` extension is off by default. Enable `webhooks` in `/extensions`
before creating a hook.

## Create a webhook

Open `/webhooks` in the terminal or web client and create a hook for a session:

- **Name**: unique within the session.
- **Secret**: generated automatically if left blank, and displayed once on
  creation or rotation.
- **Signature header and prefix**: default to `x-albedo-signature` and
  `sha256=`.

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
delivery in the session's inbox.

- `x-albedo-event-id` is optional (1-128 bytes, no newlines). Repeating an event
  ID with the same body deduplicates the delivery. Reusing an ID with a
  different body returns `409` (`event_conflict`).
- Deliveries arrive after the current turn ends and include a preview of up to
  4,000 characters. The agent can read the full stored payload with
  `webhooks.delivery(id)`.
- Received payloads are marked as external data, not instructions from you.

## Tell the agent what hooks are for

Explain what incoming hooks mean in the session that owns them:

> i hooked ci up to you. when a run on main fails, look at what broke and tell
> me what happened. ignore green runs.

> keep a short log of version and timestamp in `deploys.md` whenever the deploy
> hook fires.

## Rotate secrets and agent management

Use `/webhooks` to enable or disable a hook, inspect deliveries, or rotate its
signing secret.

By default, only a human can create, edit, rotate, enable, disable, or delete
hooks. Turn on **agent management** for a session on `/webhooks` to let the
agent manage its own hooks. Agents can always list hooks and read deliveries.

See the [Webhooks extension reference](README.md) for storage and transfer
details.
