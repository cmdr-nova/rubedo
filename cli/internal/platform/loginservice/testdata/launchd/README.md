# Launchd test fixtures

These fixtures hold native `launchctl` output captured on macOS 27.2 arm64
(build `26B123`) and macOS 15.8.2 arm64 (build `24H232`).

Each capture keeps the native structure and runtime fields while replacing
identity, executable, socket, and log paths with canonical placeholders.
Sanitization also shortens `PATH` and removes runner-only environment keys.

The directory contains these sanitized fixtures:

- `lwcr-cdhash.txt` records a running macOS 27 service with a cdhash requirement
  list with one blank hash entry and the properties `managed LWCR | has LWCR`.
- `idle.txt` comes from Astra probe `69467/base.txt`.
- `running.txt` comes from the Fable v2 real-daemon running capture.
- `path-trigger.txt` contains the event-triggers block from Astra
  `69467/path_false.txt`.
- `disabled.txt` preserves the native enabled and disabled entry syntax with
  canonical labels.
- `macos15.txt` is a separate running capture on macOS 15.8.2 arm64, build
  `24H232`, sanitized the same way.

`macos15.txt` differs from the macOS 27 shape. Its environment carries no
`OSLogRateLimit` injection, `launchctl` prints no resource or jetsam coalition
blocks, and a probabilistic guard malloc policy block appears.

Parser tests insert the observed timer, properties, and semaphore variants from
probes `69467` and `74583` into this base. Malformed edits are synthetic. Raw
investigation captures remain external evidence rather than test dependencies.
