# Runnable contract exercises

These are original, dependency-free Go fixtures for two lessons. They show how
to invalidate asynchronous search results when intent changes and how to
allocate body rows without negative sizes. They are not a Bubble Tea
implementation or a new component library.

Run from this directory with Go 1.23 or newer:

```sh
go test -v ./...
go test -race ./...
```

Translate the state fields and guards into the existing UI model rather than
adding this module to an application. A real adapter must also manage
cancellable backend contexts, debounce and timer commands, focus and key
routing, stable row identity, and terminal rendering.

The search fixture uses a clear-on-query-change policy. Retaining previous
results is also valid, but requires an explicit stale or refreshing
presentation. This latest-result policy applies to read-only search, not
automatically to writes whose effects may already be committed remotely.

**What these tests do not prove.** These tests do not establish actual
cancellation, resource cleanup, Unicode display widths, Lip Gloss geometry,
Bubbles behavior, terminal restoration, or any application integration. The
state is single-owner and deliberately not thread-safe. The race test exercises
only this fixture. It is not evidence about an upstream Charm application's
concurrency.

See [architecture and effects](../../references/architecture-and-effects.md) and
[testing and release](../../references/testing-and-release.md) for integration
obligations.
