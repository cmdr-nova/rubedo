# Bedrock (`albedo_ext_bedrock`)

`"bedrock"` ([`extension.gleam`](src/albedo_ext_bedrock/extension.gleam), on by
default) connects Claude profiles to Amazon Bedrock (`bedrock-runtime` or
`bedrock-mantle`) using AWS SigV4 or Bedrock API keys.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelsPlugin`, `ModelProviderPlugin` (`"amazon-bedrock"`),
  `ProfileModelPlugin`

`resolve` selects the Messages or Converse wire (`validate_api` accepts
`"messages"` or `"converse"`). `effective_base_url` uses the configured endpoint
or constructs one from the AWS region. `ProfileModelPlugin` supplies
Converse-specific reasoning efforts (`reasoning.efforts`) and refuses model
switches when projected Converse history holds native blocks written by another
model, while Messages profiles keep catalog efforts and Messages replay policy.

See [authentication](../../robot-docs/auth.md) and
[models](../../robot-docs/models.md).
