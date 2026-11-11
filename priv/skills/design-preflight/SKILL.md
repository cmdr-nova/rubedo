---
name: design-preflight
description: Decide where a change belongs and what it must not break before writing it. Use before adding a feature or changing behavior in an unfamiliar subsystem, or when a change touches shared state, a hot path, stored data, or an interface other code relies on.
---

# Design preflight

Before a substantial edit, identify the owner, affected contracts, and validation.
Keep small changes brief.

## Choose the owner

Read project instructions, subsystem docs, and nearby code. Name the owning
module and dependency direction. Reuse its patterns instead of adding a parallel
implementation. Resolve routine placement choices yourself. Ask only when an
unresolved choice changes scope, compatibility, data treatment, cost, or visible
behavior. Respect existing authorization and continue independent work.

For example, if a CLI and web form change one account setting, its shared service
owns validation. Client feedback does not replace that check. Verify that invalid
input leaves saved state intact. Preserve intentional differences between callers.

## Check consequences

Identify the trigger, frequency, and growing inputs. Put change-specific work
where the change happens. Assess repeated scans at realistic sizes.

Check affected interfaces, saved formats and migrations, cache prefixes,
concurrency, resource lifetime, secrets, latency, and memory. Explain partial
failure, cleanup ownership, and what survives.

For caches and buffers, assess limits and eviction. For durable records, establish
growth and preservation requirements. Do not expire history just to impose a cap.

## State the design and validation

Briefly state the owner, trigger, preserved contracts, and observable check.
Reuse adequate existing coverage. Add a test when consequential behavior lacks
coverage, following project policy. Include relevant failure cases, especially
data preservation during cleanup. Do not test documentation wording.
