Native launchctl output captured on macOS 27.2 arm64, build 26B123.

idle.txt comes from Astra probe 69467/base.txt. running.txt comes from Fable v2
real-daemon running capture. path-trigger.txt is the event-triggers block from
Astra 69467/path_false.txt. Structure and runtime fields are preserved.
Identity, executable, socket and log paths are canonical placeholders; PATH is
shortened and runner-only environment keys removed. disabled.txt retains the
native enabled/disabled entry syntax with canonical labels.

macos15.txt is a separate running capture on macOS 15.8.2 arm64, build 24H232,
sanitized the same way. It differs from the macOS 27 shape: the environment
carries no OSLogRateLimit injection, no resource or jetsam coalition blocks are
printed, and a probabilistic guard malloc policy block appears.

Parser tests insert the observed timer, properties and semaphore variants from
probes 69467 and 74583 into this base. Malformed edits are synthetic. Raw
investigation captures remain external evidence, not test dependencies.
