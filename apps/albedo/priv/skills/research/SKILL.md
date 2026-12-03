---
name: research
description: Investigate a library, tool, API, another project's implementation, or an approach and recommend a choice with evidence. Use for comparisons, implementation research, or questions to resolve before deciding. Does not apply the choice or edit project source.
---

# Research

Recommend a choice with evidence. Do not edit project source unless asked.

## Frame and investigate

Identify the intended call site and decisive constraints, such as language,
version, platform, license, cost, behavior, and ergonomics. Read existing
manifests, helpers, and similar code before comparing a small set of credible
options.

Inspect the version actually used. Record exact revisions, not moving branch
names. Prefer matching official docs or source. Use a local checkout when broad
source search helps. Otherwise, inspect the relevant authoritative page. Treat
another project's design as evidence to assess, not a template to copy.

Read internals when they affect the decision. Before generalizing across a
collection, inspect a likely counterexample. Keep conclusions within what you
inspected, including in follow-ups. Stop when evidence distinguishes the
options.

## Resolve uncertainty within scope

Distinguish source-derived behavior from measurements, deployed state, and
account-specific observations. Say what remains unverified. A decisive scratch
prototype can clarify API fit, within task permissions and resource limits. Do
not contact services, use credentials, or run costly builds or experiments
merely to complete a read-only answer.

Delegate useful independent reading only when authorized and worthwhile. Check
consequential child claims against source.

## Report

Lead with the recommendation, version, supporting evidence, and tradeoffs that
could change the choice. Give source links or paths and symbols for
verification. Distinguish what you ran, read, and inferred. State missing
evidence and its effect on the decision. Do not turn research into unrequested
implementation.
