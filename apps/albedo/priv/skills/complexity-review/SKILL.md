---
name: complexity-review
description: Review time and space complexity and unbounded growth. Use when assessing a diff's efficiency, explaining slow or large operations, or improving work that scales with history, file size, session length, or stored data.
---

# Complexity review

Assess costs that matter at expected sizes. For a review-only request, recommend
changes without applying them.

## Inspect cost and growth

Name the growing quantities, execution frequency, and whether work blocks a
request, render, or shared owner. State time and space, typical and worst cases,
and assumptions behind amortized bounds. A linear scan may be fine for small
data or infrequent work.

Look for whole-collection work after local changes, nested searches, N+1
queries, repeated sorting, string concatenation, copying, and validation. For
incremental updates, identify invalidation inputs and when full rebuilding
remains necessary. Include those inputs in cache keys and weigh invalidation
cost against benefit.

Identify retained data, its owner, and lifetime. Check stream buffers, duplicate
payloads, whole-file reads, and eviction. For durable records, assess growth,
storage cost, and retention requirements. Do not delete history merely to impose
a cap. Identify unresolved retention policy as a product decision.

## Choose evidence and report

Distinguish source-derived costs from measurements. Measure representative sizes
when uncertainty could change the recommendation. Record revision, workload, and
environment. Two sizes reveal a trend, not proof of an asymptotic bound.

Reuse checks of incremental equivalence, limits, and failures. Add tests only
for consequential behavior without adequate coverage, following project policy.
Consider empty input, limits, and partial failure. Read-only review need not
launch experiments or add tests.

Lead with the affected operation, cost, frequency, evidence, and smallest useful
fix. Explain correctness obligations and which costs are acceptable. Avoid extra
abstractions and caches for costs that no relevant path pays.
