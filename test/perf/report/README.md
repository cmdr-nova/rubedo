# performance report

`ci.py` builds the CLI and a snapshot daemon, measures replay once (five independent fresh-home samples), writes the static page, publishes when `WISP_APP_PASSWORD` is set, and exits with the gate status after publication. It never repeats a measurement. Replay results are printed as JSON in the pipeline log when publication is disabled.

Pipeline secrets, under repository Settings -> Pipelines -> Secrets:

- `WISP_APP_PASSWORD`: an app password for `okami.mom`, required only to publish.
- `OPENROUTER_API_KEY`: optional, enables live observations on main pushes and manual runs.

Fork PRs need no secrets. The daemon, CLI and kernels run model output, so `ci.py` runs `run.py` (replay and live) as the `perf-agent` user through `sudo -n -u perf-agent env -i`, passing only the variables in `isolation.py`, with writable directories under a 0700 directory perf-agent creates in `/tmp`. Before anything runs, `Sandbox.open` checks that the sudo rule exists, that perf-agent can read the checkout, and that perf-agent cannot read the CI processes' `/proc/<pid>/environ` or `mem`; any failure stops the job. All perf-agent processes are killed before publication, because `wispctl` takes its password in argv. The spindle guest gets the user and the sudo rule from ark `ec75712`.

Live holds the key in a loopback gateway inside `ci.py` (the CI uid). It forwards only `GET /v1/models` and `POST /v1/chat/completions` to OpenRouter, replaces any Authorization header with the key, and refuses requests beyond 120 (half the admission threshold). Live runs only when `/api/v1/key` reports `free_model_daily_requests.remaining >= 240` (twice a full run's 120-request upper bound), with `cohere/north-mini-code:free` pinned and requests paced at 18 per minute. These constants live in `perf.yml`. A skipped or failed live run is recorded with its reason (event, unset key, quota, HTTP 429, model unavailable, gateway budget) and the upstream status counts; live never gates and is never retried. Bonsai is not reachable from spindle's microvm, whose network guard blocks private LAN, tailnet and host addresses, so bonsai measurements and recording refreshes run locally.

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
