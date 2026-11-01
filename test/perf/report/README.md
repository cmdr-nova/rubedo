# performance report

`ci.py` builds the CLI and a snapshot daemon, measures replay once (five independent fresh-home samples), writes the static page, publishes when `WISP_APP_PASSWORD` is set, and exits with the gate status after publication. It never repeats a measurement. Replay results are printed as JSON in the pipeline log when publication is disabled.

Pipeline secrets, under repository Settings -> Pipelines -> Secrets:

- `WISP_APP_PASSWORD`: an app password for `okami.mom`, required only to publish.
- `OPENROUTER_API_KEY`: reserved for optional live observations. The current spindle guest cannot isolate the key from model-controlled processes, so adding this secret does not enable live CI.

Fork PRs need no secrets. CI live is limited to main pushes and manual runs and must use a separate unprivileged benchmark uid, with the key held only by the original uid's gateway. The spindle privilege probe (`3mzaovldyuw22`, commit `b94b0280`) found uid 970 with no passwordless sudo. CI therefore records `live skipped: no isolation` when a key is set, before querying quota or sending any model request. There is no same-uid fallback. After runner isolation is available, live admission must check `/api/v1/key` for `free_model_daily_requests.remaining >= 240` (twice a full live run's 120-request upper bound), pin `cohere/north-mini-code:free`, pace at 18 requests/minute and classify 429 and missing-model failures without gating. These reserved constants live in `perf.yml`. No live measurement is retried. Bonsai is not reachable from spindle's microvm: its network guard blocks private LAN, tailnet and host addresses. Bonsai measurements and recording refreshes run locally.

The public site is `https://sites.wisp.place/okami.mom/albedo-perf`. Only push results from main advance `data/main/latest.json`. The main history follows first-parent commit order, so an older pipeline finishing late cannot move the baseline backwards. Branch and manual results get run pages without changing main.

## local publication

Run inside the repository with `wispctl` on PATH and `WISP_APP_PASSWORD` in the environment:

```sh
python3 test/perf/report/publish.py /path/to/replay-results.json
python3 test/perf/report/publish.py /path/to/replay-results.json --live /path/to/live-results.json
```

Live and replay results must have the same commit. Live results never update the gate. `--live-status status.json` adds a live status record with `provider`, `model`, `status` and `reason`; CI writes it even when live is skipped. The publisher pulls the site, merges the run, regenerates its pages, deploys, and reads its run back over HTTPS. A lost deployment gets at most three pull-merge-deploy attempts. Pull errors abort unless the public site returns 404 (first deployment). Concurrent deployment verification cannot provide a transactional write: a deployment that starts later can still overwrite an earlier writer after its verification. A lost run must be republished from its retained JSON; measurements are not rerun.

CI installs the pinned wispctl flake in `ci.py` only when publication is enabled. Refresh that pin deliberately when upgrading the publisher.

## preview

`render.py SITE_DIRECTORY` rebuilds a previously pulled site offline. It reads `data/runs/<sha>.json`, optional `data/live/<sha>.json`, and main's `data/main/history.json` (an array of `{commit, gated}` summaries in commit order) and `latest.json`. It does not recompute metrics or verdicts. Each page keeps its numerical tables when the chart CDN is unavailable. Charts show up to 90 main commits; JSON and run pages retain the full history.

```sh
wispctl pull okami.mom --site albedo-perf --path /tmp/albedo-perf-site
python3 test/perf/report/render.py /tmp/albedo-perf-site
python3 -m http.server 8080 --directory /tmp/albedo-perf-site
```
