# internal companion API reference

Generated from [OpenAPI](openapi.yaml) by
`go -C cli generate ./internal/daemon`. Audience grouping does not grant or
restrict access.

See [API workflows](http-api-workflows.md) for conditional edits and recovery.

## authorizeHostedBrowser

`GET /server/iroh/browsers/{signer_id}`

Recovery: `safe-read`.

## recordHostedBrowserConnection

`POST /server/iroh/browsers/{signer_id}/connected`

Recovery: `no-automatic-replay`.

## registerIrohCompanion

`POST /server/iroh/ready`

Recovery: `no-automatic-replay`.

## redeemHostedBrowserInvitation

`POST /server/iroh/redeem`

Recovery: `no-automatic-replay`.
