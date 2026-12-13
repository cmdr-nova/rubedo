# Maintain the Albedo wiki

Read the [repository instructions](../AGENTS.md) and [index](README.md). Write
for engineers and agents changing Albedo.

## Verify claims

Read the owning implementation, relevant callers and failure paths. Check
commands, paths, signatures, defaults, bounds and errors against current source.
Link that source beside the claim using a relative path. Tests can support a
claim. Missing coverage alone cannot disprove it.

Distinguish contributor policy from runtime guarantees. Investigate conflicts.
Use versioned external evidence for provider policy, deployments and browser
behavior. Document a measurement only with its fixture, revision, environment,
command and result artifact. Omit unverifiable claims and report the gap.

## Keep one owner

Keep shared rules in [Change Albedo](contributing.md). Follow its
[Marmot rule](contributing.md#use-marmot-for-database-access) in SQL examples.
Keep interface-specific advice on retries, concurrency, trust, recovery and
cleanup beside the interface. Preserve failure conditions and guidance that
affect callers.

Give each page one purpose. Link related pages both ways where useful. Fix
incoming links when moving content. Never redirect an old anchor to an unrelated
topic. Link to current inventories or give a regeneration command. Keep
temporary reports and working notes outside the wiki.

## Write and check the page

Use plain language, concrete subjects and sentence-case headings. Write
instructions as commands. Use numbered steps for sequences, bullets for parallel
items and code font for paths, symbols, flags and commands. Avoid em dashes,
semicolons, decoration and unsupported promises.

Run `test/quick.sh format docs-links` and `git diff --check`. Read related pages
together for inconsistent terminology or duplicate guidance. Test behavior
changes in the owning subsystem. Avoid tests of wording or headings. Report what
you verified, what you omitted for lack of evidence and which checks ran.
