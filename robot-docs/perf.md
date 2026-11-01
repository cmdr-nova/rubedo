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

Provider request bytes are identical across replay runs. Client hydration bytes vary by a few bytes per read (attach bytes varied by up to 48 B in 51 KB across five runs), because event payloads carry timestamps and durations; the one-percent byte rule absorbs this.

The replay gateway stores real response status, headers and exact decoded SSE body bytes. It sends those SSE bytes with bounded writes and deterministic HTTP content-length framing. It does not reproduce upstream packet timing or transfer-encoding boundaries. The recorded provider model is explicit. Sampling parameters for recording are temperature zero, seed 42 and max_tokens 512.

## Freshness

Each recorded request has SHA-256 digests for its system prompt, tool schemas and message shapes. Per-run fixture paths and UUIDs are normalized before hashing. Replay reports changed categories in `scenarios.<name>.recordings.stale_turns`; staleness does not fail the memory or byte gate. Recordings retain their UTC creation time and model. A stale recording needs deliberate refresh against bonsai, not a synthetic response edit.

## Retained growth per turn

`retained_turn_tree_pss` is about 21 KB per turn over the long scenario's 40 turns, and `retained_turn_beam` about 18 KB. A 160-turn diagnostic on valefar located it in the daemon process: BEAM memory stops growing after about 40 turns, and the remaining PSS growth (54.2 MB at turn 1 to 56.1 MB at turn 160) slows from 19 KB per turn over turns 1-40 to 2.6 KB per turn over turns 120-160. The daemon's SQLite writer connection uses SQLite's default 2 MB page cache (readers and the checkpoint connection set `cache_size=-128`), and the growth matches that cache filling while the transcript database grows by about 2.7 KB per turn. The growth is therefore bounded. The gate compares the 40-turn slope with the baseline and a budget, so a per-turn leak adds to this warm-up slope and shows as a regression.

## Comparison

Results schema version 1 contains scenario medians, median absolute deviations (MAD), raw samples, request rows and derived gates. The gates cover empty-daemon PSS, the PSS/BEAM slopes across 1/5/20 sessions, retained PSS/BEAM growth over forty turns, maximum transient turn PSS, mean request bytes per turn and its slope, and long-session attach bytes.

`budgets.toml` contains absolute ceilings and memory regression floors. A memory baseline regression exceeds the maximum of three MADs (current or baseline), five percent of the baseline, and the metric's floor. A wire regression exceeds one percent. An absolute budget also applies, preventing repeated small regressions from accumulating. Any changed byte count remains visible in the result. Only an HTTP 404 means no published baseline yet; other fetch failures stop comparison.

Live results are observations and never produce a failed performance verdict. A live transport failure remains an execution failure, not a passing measurement. CI publication must report the skip or failure reason separately.

## Output safety

Private daemons receive an explicit environment allowlist: PATH, HOME and TMPDIR under the fixture, LANG, fixed VM flags, and the ALBEDO variables required for the private snapshot. They never inherit the caller's provider credentials. The daemon profile uses a dummy key. Only an external provider gateway may hold a real key.

`SecretScanner` rejects provided credential values and recognizable API keys, AWS credentials, JWTs and private-key headers before a result or recording is written. It also scans decoded SSE and reconstructed model deltas, since a key can span chunks. Report generation must scan every generated or restored site file before publication. Errors report the affected output and match category, never a matched value. A secret scan is a second check, not a sandbox: live tools require an isolated execution boundary.

MacOS supports recording orchestration only; it does not report Linux PSS/USS. Live model tools must not execute under the developer's host account. The recording launcher provides the required container boundary. CI live execution similarly requires a separate unprivileged UID from the key-holding gateway, or is skipped with a no-isolation reason.

## Isolated recording

Run `python3 test/perf/record_container.py --out /tmp/perf-recordings-<id>` on valefar from a checkout other than the working one. The launcher copies the tracked source to a private temporary directory (mode 0700), builds the snapshot daemon and CLI inside `nix develop`, and records every scenario in one container. The local `alpine:3.22` image must exist; the launcher pins it by image ID. `--memory 8g`, `--cpus 4`, `--pids 4096` (the fan-out scenario's 20 sessions need it) and `--timeout 3600` bound the run; `--scenario` is diagnostic only.

The container runs as UID 65534 with every capability dropped, no-new-privileges, a read-only root, Docker's default seccomp profile, tmpfs `/home` and `/tmp`, and `--network none`. Source, daemon, CLI and the Nix-store closure of the commands they run are read-only mounts; `ps` comes from the flake's locked nixpkgs. The recordings directory is the only writable mount. No host environment, Docker socket, credentials or home directory enters it. Docker's `runsc` (gVisor) runtime is used when present; valefar has only runc.

A host bridge forwards a Unix socket to bonsai at 127.0.0.1:8899 and nowhere else; inside, a second bridge serves that socket on 127.0.0.1:8899. Before recording, a real agent cell in the same container must fail to reach 1.1.1.1, 10.0.0.30 and the Docker host, fail to read an unmounted host file, and see no Docker socket; `isolation.json` keeps the result. `/tmp/bonsai-gpu.lock` is held only while the recording container runs, not during the build or the probe. Afterwards the container is removed, a second container with the same limits makes the output readable, `SecretScanner` checks every file, and only then are the files copied to `--out`. A failed run copies nothing. Commit the scenario recordings, not `results.json` or `isolation.json`.
