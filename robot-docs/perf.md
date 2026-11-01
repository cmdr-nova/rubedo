# Performance checks

`test/perf/run.py` measures retained memory and HTTP payload bytes through the real daemon. Replay uses committed bonsai SSE responses. Live mode uses an OpenAI-compatible provider and does not gate memory regressions.

## Commands

```sh
nix develop -c go -C cli build -o bin/albedo ./cmd/albedo
nix develop -c python3 test/perf/run.py --mode replay --runs 5 --out /tmp/perf/results.json
python3 test/perf/compare.py /tmp/perf/results.json --baseline https://albedo-perf.wisp.place/data/main/latest.json
```

`ALBEDO_TEST_DAEMON` accepts a launcher from `test/snapshot-daemon.sh`. Without it, the shared E2E harness builds one snapshot for the whole invocation. `ALBEDO_TEST_CLI` selects a prebuilt CLI. Each repetition gets a new hermetic daemon home. The harness stops all private daemons on success and failure. A failed measurement is not retried.

`--scenario NAME` selects a diagnostic subset without the full regression gate. A full run covers boot, five chat turns, eight coding turns, forty long-session turns, one turn in each of twenty sessions, and a parent with three child sessions. Coding reads and edits a small fixture and runs its unit tests. Child sessions mail their parent. The long scenario measures HTTP hydration and a real `albedo sessions read` client.

## Memory

Linux measurements require `/proc/<pid>/smaps_rollup` and an inspect-enabled daemon. `measurement.py` reuses `test/manual/agent_density.py` process discovery and PSS accounting. Every 50 ms it samples tree PSS and USS. The tree includes daemon descendants and active CLI commands. A test-only Erlang probe samples BEAM total memory at the same cadence inside the daemon, avoiding a new inspection VM per sample.

A retained checkpoint waits 300 ms for the session's two quiet hibernation ticks, then performs a major GC of every live BEAM process through the inspect node. It reports `erlang:memory()` categories, process PSS/USS, and each session actor's process memory plus processes whose OTP ancestors include that actor. Shared daemon processes are not attributed to individual sessions. Kernel USS is reported separately. PSS includes allocator carriers and shared pages; BEAM allocated bytes distinguish live term growth from retained carriers.

A peak is a sampled maximum, not an allocation trace. An operation shorter than 50 ms can fall between samples. Retained checkpoints use one fixed settling rule; they do not repeat GC until a favorable number appears.

## HTTP bytes

`transport.py` places a transparent TCP proxy in front of the provider gateway and another in front of the daemon API. Counters include HTTP headers, request compression and chunk framing. They exclude TCP/IP headers and retransmissions. Provider rows include request and response bytes and reported prompt/cached tokens. Control-plane readiness polling bypasses the measured API connection; a fixed full-state read after each settled turn measures client hydration without counting a timing-dependent number of polls.

The replay gateway stores real response status, headers and exact decoded SSE body bytes. It sends those SSE bytes with bounded writes and deterministic HTTP content-length framing. It does not reproduce upstream packet timing or transfer-encoding boundaries. The recorded provider model is explicit. Sampling parameters for recording are temperature zero, seed 42 and max_tokens 512.

## Freshness

Each recorded request has SHA-256 digests for its system prompt, tool schemas and message shapes. Per-run fixture paths and UUIDs are normalized before hashing. Replay reports changed categories in `scenarios.<name>.recordings.stale_turns`; staleness does not fail the memory or byte gate. Recordings retain their UTC creation time and model. A stale recording needs deliberate refresh against bonsai, not a synthetic response edit.

## Comparison

Results schema version 1 contains scenario medians, median absolute deviations (MAD), raw samples, request rows and derived gates. The gates cover empty-daemon PSS, the PSS/BEAM slopes across 1/5/20 sessions, retained PSS/BEAM growth over forty turns, maximum transient turn PSS, mean request bytes per turn and its slope, and long-session attach bytes.

`budgets.toml` contains absolute ceilings and memory regression floors. A memory baseline regression exceeds the maximum of three MADs (current or baseline), five percent of the baseline, and the metric's floor. A wire regression exceeds one percent. An absolute budget also applies, preventing repeated small regressions from accumulating. Any changed byte count remains visible in the result. Only an HTTP 404 means no published baseline yet; other fetch failures stop comparison.

Live results are observations and never produce a failed performance verdict. A live transport failure remains an execution failure, not a passing measurement. CI publication must report the skip or failure reason separately.

## Output safety

Private daemons receive an explicit environment allowlist: PATH, HOME and TMPDIR under the fixture, LANG, fixed VM flags, and the ALBEDO variables required for the private snapshot. They never inherit the caller's provider credentials. The daemon profile uses a dummy key. Only an external provider gateway may hold a real key.

`SecretScanner` rejects provided credential values and recognizable API keys, AWS credentials, JWTs and private-key headers before a result or recording is written. It also scans decoded SSE and reconstructed model deltas, since a key can span chunks. Report generation must scan every generated or restored site file before publication. Errors report the affected output and match category, never a matched value. A secret scan is a second check, not a sandbox: live tools require an isolated execution boundary.

MacOS supports recording orchestration only; it does not report Linux PSS/USS. Live model tools must not execute under the developer's host account. The recording launcher provides the required container boundary. CI live execution similarly requires a separate unprivileged UID from the key-holding gateway, or is skipped with a no-isolation reason.

## Isolated recording

Run `python3 test/perf/record_container.py --out /tmp/perf-recordings-<id>` on valefar from an isolated checkout. The launcher snapshots source, builds the daemon and CLI with `nix develop`, and holds `/tmp/bonsai-gpu.lock` until recording and scanning finish. A local `alpine:3.22` image must exist; the launcher resolves its immutable image ID. `--memory 8g`, `--cpus 4` and `--timeout 3600` bound the recording; `--scenario` is diagnostic only.

The container has no network, runs as UID 65534 with no capabilities and no-new-privileges, a read-only root, default seccomp, and tmpfs home/tmp. Source, daemon, CLI and only their runtime Nix-store closures are read-only mounts. The recordings directory is the only writable host mount. No host environment, Docker socket, credentials or home directory enters it. If Docker advertises `runsc`, the launcher selects it; valefar currently advertises only runc.

A host Unix bridge connects only to bonsai at 127.0.0.1:8899. Its socket is mounted read-only, and a container bridge makes it available on loopback. Before recording, a real daemon agent cell must fail to connect to public, LAN and Docker-host addresses and fail to read an unmounted host canary. `isolation.json` records those checks. After all scenarios, the container is removed, then `SecretScanner` scans every output and decoded recording. Only a successful scan copies files to `--out`; temporary inputs and the bridge are removed on exit. Review and commit only the scenario recording JSON, not local results or isolation evidence.
