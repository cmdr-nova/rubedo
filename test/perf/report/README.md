# performance report

Two workflows measure albedo's memory and wire bytes.

- `perf.yml` (push to main, pull requests to main, manual) is the gate. `ci.py` runs the report tests, builds the CLI and a snapshot daemon, replays the recorded bonsai scenarios once (five fresh-home samples each), publishes the run, and exits with the gate status after publication. It never repeats a measurement. The replay result is printed as JSON in the pipeline log, so fork PRs without secrets still show it. A replay that crashed leaves a partial result with no gated numbers; `ci.py` publishes nothing then.
- `perf-live.yml` (push to main, manual) runs the same scenarios once against a real model through `live_ci.py` and records the result. Live never gates. It is a separate workflow because a live run takes longer than the gate should (the long and kernel scenarios alone are about 20 minutes of real generation), and spindle stops a workflow at 40 minutes.

Pipeline secrets, under repository Settings -> Pipelines -> Secrets:

- `WISP_APP_PASSWORD`: an app password for `okami.mom`, used to write records and deploy sites.
- `BONSAI_URL` and `BONSAI_TOKEN`: optional, live runs against bonsai (preferred when both are set).
- `OPENROUTER_API_KEY`: optional, live runs against OpenRouter when bonsai is not configured.

## isolation

The daemon, CLI and kernels run model output, so both workflows run `run.py` as the `perf-agent` user through `sudo -n -u perf-agent env -i`, passing only the variables in `isolation.py`, with writable directories under a 0700 directory perf-agent creates in `/tmp`. Before anything runs, `Sandbox.open` checks that the sudo rule exists, that perf-agent can read the checkout, and that perf-agent cannot read the CI processes' `/proc/<pid>/environ` or `mem`; any failure stops the job. All perf-agent processes are killed before a site is deployed, because `wispctl` takes its password in argv. The spindle guest gets the user and the sudo rule from ark `ec75712`.

Live holds the provider token in a loopback gateway inside `live_ci.py` (the CI uid). It forwards only `GET /v1/models` and `POST /v1/chat/completions` to one upstream base URL, replaces any Authorization header with the token, and refuses requests beyond `PERF_LIVE_MAX_REQUESTS` (250; the eight recorded scenarios make 190). When `BONSAI_URL` and `BONSAI_TOKEN` are both set, live uses bonsai: the model is the first id from its `/models`, there is no quota check, requests are paced at 25 per minute (ci.klbr.net rate-limits about 30), and the gateway forwards one chat at a time, because the route answers a second concurrent chat with 429. The route also forces `bonsai-2-27b` and clamps `max_tokens` to 4096. Bonsai answers 429 while another caller holds it; live waits for it, polling its model list every 30 seconds for up to 12 minutes, and records `skipped: bonsai busy` if it never frees. A 429 after the run has started stays a recorded failure. `BONSAI_URL` without `BONSAI_TOKEN` is logged and ignored. Otherwise live uses OpenRouter, only when `/api/v1/key` reports at least twice the request cap in `free_model_daily_requests.remaining`, with `cohere/north-mini-code:free` pinned and requests paced at 18 per minute. These constants live in `perf-live.yml`. A skipped or failed live run is recorded with its reason (event, unset key, quota, HTTP 429, model unavailable, gateway budget) and the upstream status counts; live is never retried.

## where results live

Records are the store. Each run writes atproto records in okami.mom's repo; records hold only strings and integers, because the atproto data model has no floats, so numbers travel as JSON text.

- A replay run is a `pet.nekomimi.albedo.perf.run` record, rkey = the commit sha (`<sha>-2` and so on when a commit runs again). `summary` holds the gated numbers and per-scenario memory and wire values; the full results.json is the `result` blob; `committedAt` orders main's history; `url` is the run's page. CI logs it as `perf report: https://sites.wisp.place/okami.mom/albedo-perf/<sha7>/` (with the rkey's `-N` suffix for a rerun).
- A live run is a `pet.nekomimi.albedo.perf.live` record, rkey = the commit sha. `status` says whether it ran and why not, `scenarios` holds what the run page draws, and the full live results.json is the `result` blob.

`publish.py replay` uploads the blob and claims the record (createRecord with an explicit rkey fails if it exists, so two runs never share a record), then updates the site. `publish.py live` writes the live record. Both refuse a replay result without gated numbers.

One site, `albedo-perf`, serves every run. It is a static app deployed with `wispctl --spa`, so every path answers `index.html` and the page reads the route itself; nothing per run is deployed, so runs never race a deploy, the site's manifest does not grow and nothing needs pruning. `publish.py` builds it, hashes everything it serves into `version.json`, reads the live `version.json` back and deploys only when the hashes differ and the run is a push or a manual run on main, so another branch never rolls the app back and a pull request never deploys. After a deploy it waits until the site serves the new version. `publish.py site --event push --ref refs/heads/main` does only that step.

Before this, every run deployed its own `albedo-perf-<sha7>` site with its results in `data/run.json`. Those sites still exist; their records are drawn by the new site, so the old sites can be deleted with `wispctl site delete okami.mom --site albedo-perf-<sha7> --yes`.

The gate's baseline is chosen per gated number among main-push run records whose commit is an ancestor of the commit under test (`git merge-base --is-ancestor`, after unshallowing the clone): the newest record that passed that number (`pass` or `improved`), or that `test/perf/accepted.toml` names for it with the value it measured. A regressed number therefore stays red on later pushes until someone accepts it in the repo. `ci.py` composes the chosen numbers from the records' summaries, logs where each came from, and passes them to `run.py --baseline`; each compared number carries its `base_commit`. With no such record, only budgets apply. For each regressed number the result carries `accept`, the accepted.toml line that would accept it; the CI log prints those lines at the end and the run page shows them under its header.

## the site

`/` lists runs newest first (main pushes tagged, failures red), each linked to its page and to its record on pdsls.dev, 40 at a time. `/<sha7>/` (or any longer prefix of the sha, plus `-N` for a rerun) is a run's page, `/main/` the latest main push by commit time. A short sha that names two commits lists both; a record without gated numbers (a replay that crashed) has no page and is left out of the index.

Every route reads okami.mom's PDS at view time: `com.atproto.repo.listRecords` for the run records (100 a page; rkeys are shas, not times, so the index needs every page to sort, and stops after 20 pages), `getRecord` for the commit's live record (`<sha>`, then `<sha>-2`, ... until one is missing), and `com.atproto.sync.getBlob` for the run's own result blob only; the compared run needs only the summary in its record. The PDS (the reference PDS, 0.5.38, behind Cloudflare) sends `Access-Control-Allow-Origin: *` on all three, checked from a page on sites.wisp.place, and sends no rate-limit headers; the reference PDS's own limit, when enabled, is 3000 requests per five minutes per IP. Its fetches bypass the browser's HTTP cache: the PDS sends CORS headers only to requests that carry an Origin (with `Vary: Origin`), and Chrome reused a copy cached for another origin and failed the fetch. The page keeps answers in its own Cache API store instead: records for a minute, blobs (content-addressed, about 1 MB each) until twelve newer ones push them out. A cold run page makes five requests (plc.directory, one listRecords page, the blob, two getRecord), a warm one none.

## the run page

Each run's page answers whether the commit made albedo heavier and where. A header bar holds the gate chip, a one-sentence verdict, the commit and a picker for the run to compare with (default: its baseline main run). Tiles show the headline numbers (six, plus kernel at rest, kernel memory per cell and the kernel pool when the result carries them; the per-turn tile is the BEAM leak gate with process memory as a secondary line) in decimal units with their change against the compared run, a budget bar, and a sparkline once main has three runs; exact bytes and noise are in tooltips. A number measured once is labelled as such and only counts as moved at 5% or more. Arrows are red only when the gate failed that metric. "What moved" lists changes larger than three times the noise. Each scenario card charts the private memory kept after each step with each turn's peak, and bytes per model request; its raw numbers are behind a disclosure. A Replay/Live toggle switches the scenario cards to this commit's newest live record. The history chart covers every main push, with metric tabs, a ±3×MAD noise band and the budget when it is near the data.

The page draws the run from its result blob and compares it with the summaries in the other records, so an old run compares against runs made after it. Charts use Apache ECharts 6.1.0 from jsDelivr, pinned with an SRI hash of `dist/echarts.min.js` taken from the npm tarball (verified against the registry's sha512), with the canvas renderer and the built-in `default` and `dark` themes switched at runtime with `prefers-color-scheme`. `app.js` computes what it draws from the blob the way `render.py`'s `timeline()` does for live records; change both together. Without JavaScript the page says it needs it.

## local use

With `wispctl` on PATH and `WISP_APP_PASSWORD` in the environment:

```sh
python3 test/perf/report/publish.py replay /path/to/replay-results.json
python3 test/perf/report/publish.py live status.json --result live.json --commit <sha> --ref <ref> --event manual
```

`python3 test/perf/report/render.py SITE_DIRECTORY --serve 8765` builds the site and serves it at http://127.0.0.1:8765/ with the same SPA fallback, reading the real records. `--did` and `--pds` point it at another repo, for example a local mock PDS.
