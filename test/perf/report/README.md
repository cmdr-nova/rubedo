# performance report

`ci.py` builds the CLI and a snapshot daemon, measures replay once (five independent fresh-home samples), writes the static page, publishes when `WISP_APP_PASSWORD` is set, and exits with the gate status after publication. It never repeats a measurement. Replay results are printed as JSON in the pipeline log when publication is disabled.

Pipeline secrets, under repository Settings -> Pipelines -> Secrets:

- `WISP_APP_PASSWORD`: an app password for `okami.mom`, required only to publish.
- `BONSAI_URL` and `BONSAI_TOKEN`: optional, live observations against bonsai (preferred when both are set).
- `OPENROUTER_API_KEY`: optional, live observations against OpenRouter when bonsai is not configured.

Fork PRs need no secrets. The daemon, CLI and kernels run model output, so `ci.py` runs `run.py` (replay and live) as the `perf-agent` user through `sudo -n -u perf-agent env -i`, passing only the variables in `isolation.py`, with writable directories under a 0700 directory perf-agent creates in `/tmp`. Before anything runs, `Sandbox.open` checks that the sudo rule exists, that perf-agent can read the checkout, and that perf-agent cannot read the CI processes' `/proc/<pid>/environ` or `mem`; any failure stops the job. All perf-agent processes are killed before publication, because `wispctl` takes its password in argv. The spindle guest gets the user and the sudo rule from ark `ec75712`.

Live holds the provider token in a loopback gateway inside `ci.py` (the CI uid). It forwards only `GET /v1/models` and `POST /v1/chat/completions` to one upstream base URL, replaces any Authorization header with the token, and refuses requests beyond 120. Live runs only on main pushes and manual runs. When `BONSAI_URL` and `BONSAI_TOKEN` are both set, live uses bonsai: the model is the first id from its `/models`, there is no quota check, requests are paced at 25 per minute (ci.klbr.net rate-limits about 30), and the gateway forwards one chat at a time, because the route answers a second concurrent chat with 429. The route also forces `bonsai-2-27b` and clamps `max_tokens` to 4096. `BONSAI_URL` without `BONSAI_TOKEN` is logged and ignored. Otherwise live uses OpenRouter, only when `/api/v1/key` reports `free_model_daily_requests.remaining >= 240` (twice a full run's 120-request upper bound), with `cohere/north-mini-code:free` pinned and requests paced at 18 per minute. These constants live in `perf.yml`. A skipped or failed live run is recorded with its reason (event, unset key, quota, HTTP 429, model unavailable, gateway budget) and the upstream status counts; live never gates and is never retried.

## where results live

Every run (main push, PR, manual) is published once and never redeployed:

- an atproto record in okami.mom's repo (collection `pet.nekomimi.albedo.perf.run`, rkey = the commit sha, `<sha>-2` and so on when a commit runs again). Records hold only strings and integers, because the atproto data model has no floats: `summary` is the JSON text of the gated numbers and per-scenario memory and wire values, and the full replay and live results.json files are blobs (`result`, `live`). `committedAt` orders main's history.
- its own site, `albedo-perf-<sha7>` (same suffix as the rkey), at `https://sites.wisp.place/okami.mom/albedo-perf-<sha7>/`. CI logs the URL as `perf report: <url>`.

`publish.py` uploads the blobs, claims the record (createRecord with an explicit rkey fails if it exists, so two runs never share a record or a site), renders the site, deploys it, and reads `data/run.json` back. If the deploy fails, the record is deleted, so no record points at a missing site. There is no shared index site and nothing is pulled.

The gate's baseline is the latest main-push record whose commit is an ancestor of the commit under test (`git merge-base --is-ancestor`, after unshallowing the clone); `ci.py` fetches its `result` blob and passes it to `run.py --baseline`. With no such record, only budgets apply.

Each run's page answers whether the commit made albedo heavier and where. A header bar holds the gate chip, a one-sentence verdict, the commit and a picker for the run to compare with (default: its baseline main run). Tiles show the headline numbers (six, plus kernel at rest, kernel memory per cell and the kernel pool when the result carries them; the per-turn tile is the BEAM leak gate with process memory as a secondary line) in decimal units with their change against the compared run, a budget bar, and a sparkline once main has three runs; exact bytes and noise are in tooltips. Arrows are red only when the gate failed that metric. "What moved" lists changes larger than three times the noise. Each scenario card charts the memory kept after each step with each turn's peak, and bytes per model request; its raw numbers are behind a disclosure. A Replay/Live toggle switches the scenario cards to the live run. The history chart covers every main push, with metric tabs, a ±3×MAD noise band and the budget when it is near the data. The page fetches all records at view time from the PDS's public `com.atproto.repo.listRecords` (CORS `*`, paged 100 at a time), so an old page compares against runs made after it. Records whose summary has no gated numbers (a replay that crashed before publish.py refused them) are ignored. Charts use Apache ECharts 6.1.0 from jsDelivr, pinned with an SRI hash of `dist/echarts.min.js` taken from the npm tarball (verified against the registry's sha512), with the canvas renderer and the built-in `default` and `dark` themes switched at runtime with `prefers-color-scheme`. Without JavaScript the page shows the gate's numbers in a table.

## local publication

Run inside the repository with `wispctl` on PATH and `WISP_APP_PASSWORD` in the environment:

```sh
python3 test/perf/report/publish.py /path/to/replay-results.json [--live live.json] [--live-status status.json]
```

## preview

`render.py SITE_DIRECTORY results.json [--live f] [--live-status f]` renders one run's site offline. `--did` and `--pds` point its page at another repo, for example a local mock PDS serving `listRecords`.
