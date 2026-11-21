---
name: writing-tests
description: Decide what test to write, keep, or delete in albedo. Use when adding tests for a change, reviewing coverage, or pruning the suite. Keep a test only when it fails for a plausible defect in required behavior that no cheaper test catches. Put each check in the cheapest tier that can observe the defect, and prefer generated inputs and reference models over hand-picked examples.
---

# Writing tests

Read the [test policy](../../../robot-docs/writing-tests.md) before writing,
reviewing, or deleting a test. It owns the rules. Read
[test execution](../../../robot-docs/testing.md) for how suites run, property
seeds and budgets, contracts, and discovery runs.

Check each test against these questions before committing it:

1. Which plausible defect fails it, and does no cheaper test already fail for
   that defect?
2. Is it in the cheapest tier that can see the defect: pure logic, an in-process
   state machine, a cross-language contract, or the real daemon?
3. Does its oracle come from the contract, a property, or a model too simple to
   share the bug, rather than from the implementation?
4. Did you plant that defect and see the test fail?
5. Does it wait on events, with at least 10 seconds for an expected event and a
   short wait for something that must not happen?
6. If it found a product bug, did you fix the product and keep the case as a
   named regression?

Say what significant behavior you left untested, and report real suite results.
