# Performance reporting

The [performance workflow](../../.tangled/workflows/perf.yml) measures Albedo's
memory, HTTP traffic, and disk writes using recorded bonsai responses.
[Performance checks](../../robot-docs/perf.md) defines the measurements and
replay commands. This guide covers CI, publication, and interpretation.

## Run the CI gate

The workflow runs on pushes to `main`, pull requests to `main`, and manual
triggers. [`ci.py`](ci.py) runs the performance and report tests, builds the CLI
and a snapshot daemon, and takes five fresh-home samples per selected scenario.
It invokes measurement once in replay mode without retrying a failed
measurement, though the runner also supports recording.

Pull requests run the four required workloads and report their verdict in the
job log. Main pushes and manual runs replay all nine scenarios and build the
report.

The orchestration produces these outcomes:

- Tests, build, isolation probes, baseline lookup, or timeouts can fail before a
  completed result exists. Daemon build, startup, isolation, and unfinished
  replay failures exit before the completed-result summary.
- After each replay scenario, the runner saves completed observations and all
  metrics whose inputs are available. A scenario exception records its name and
  reason and lets subsequent scenarios finish. An interrupted run lists pending
  scenarios in its last saved result, so CI prints available metric verdicts and
  fails incomplete measurements without publishing them as baselines.
- For a completed result, CI prints the replay process exit status and a compact
  gate summary before the full JSON. The summary names each failed metric and
  its ceiling or regression limit, along with baseline sources and acceptance
  guidance where applicable, so a truncated raw log still explains the verdict.
  Full runs build the site even without publishing credentials.
- Without `WISP_APP_PASSWORD`, CI skips publication and logs that credentials
  are absent. When the public baseline service is unreachable, CI reports that
  loss of historical comparisons and checks the absolute budgets.
- With credentials, CI attempts publication after verifying measurement-user
  cleanup and building the site. CI prints the publication process exit status
  and reports a publisher exit failure separately, while enforcing the replay
  verdict, isolation, and report build.

The deployment setup uses `WISP_APP_PASSWORD`, an app password for `okami.mom`,
under repository **Settings** > **Pipelines** > **Secrets**. That secret
authorizes record writes and site deployment. Repository secret settings and
external scheduler behavior are deployment configuration, not properties proved
by this code.

## Isolate measurement from publication

Model-controlled code runs as `perf-agent` through
`sudo -n -u perf-agent env -i`. [`isolation.py`](isolation.py) owns the
environment allowlist and creates a mode-0700 directory under `/tmp` with
private home and temporary directories.

Before starting measurement, `Sandbox.open` runs these checks:

- The `sudo` invocation works.
- The UID can read `perf/run.py`.
- The UID cannot read nonempty `environ` or `mem` data for the supplied CI
  process and parent PIDs.

Tests and the CLI build happen before those probes. The probes do not inspect
every CI process, every checkout file, or the complete sudo policy.

After copying the result, CI kills processes under the measurement UID, checks
that none remain, and removes its directory before starting publication. Cleanup
failure prevents publication. That ordering matters because
[`publish.py`](publish.py) passes the password in `wispctl`'s argv. Dedicate the
`perf-agent` UID to this runner's measurement work, because concurrent
measurements sharing that UID would interfere with cleanup.

The recorded infrastructure setup provisions the spindle guest's user and sudo
rule through ark `ec75712`. Retain that deployment reference when investigating
the host. The local probes check the current host's selected boundaries, not
that external revision or every possible process-visibility channel.

## Select a baseline

[`ci.baseline`](ci.py) reads public records, unshallows the clone when needed,
excludes the candidate SHA, and selects main-push ancestors. It orders them by
commit instant, then record creation time.

[`records.baseline`](records.py) selects each metric independently, so a
composite baseline can draw metrics from different commits. A metric is eligible
when any of these conditions holds:

- Its verdict is `pass`, with no comparison baseline or a value at least as high
  as that baseline.
- Its verdict is an advisory regression within the absolute budget.
- Its value is lower than its comparison baseline and the next newer encountered
  result also reports a lower value. That condition covers both `improved`
  results and `pass` results whose drop fell inside the noise floor, making the
  older of those consecutive lower results eligible.
- [`accepted.toml`](../accepted.toml) names its commit and exact measured value,
  with an acceptance reason.

A single low measurement must not tighten the baseline and fail later normal
measurements. The [baseline tests](report_test.py) cover that noise defense,
per-metric selection, and exact-value acceptance.

Historical blocking regressions require explicit acceptance. A later fix can
still pass. Acceptance changes baseline eligibility, not the absolute ceilings
in [`budgets.toml`](../budgets.toml).

CI logs each selected metric's source and passes the composite baseline to the
runner. The comparison skips a metric when its measurement tag differs from the
candidate's tag, treating missing tags as `legacy`. Skipping mismatched tags
keeps absolute ceilings enforced when a workload contract changes, without
comparing incompatible measurements. The first passing result with the new tag
can supply subsequent baselines.

Compared metrics retain `base_commit`. With no eligible ancestor baseline, only
budgets apply. Blocking baseline regressions carry suggested `accept` entries,
printed in CI and shown on the run page. Review the measurement and add a reason
before accepting an entry.

## Publish records and shared assets

[`records.py`](records.py) writes `pet.nekomimi.albedo.perf.run` records in
`okami.mom`'s ATProto repository. The record key starts with the commit SHA, and
reruns try suffixed keys such as `<sha>-2`. Record creation uses explicit keys
and relies on the PDS rejecting collisions.

`summary` stores numeric summaries as JSON text because ATProto has no
floating-point scalar type. `result` is a structured blob reference to the full
results JSON. `committedAt` orders commit history, and `url` identifies the
report page. A typical URL is
`https://sites.wisp.place/okami.mom/albedo-perf/<sha7>/`, with the rerun suffix
when applicable.

Publication uploads the result and claims the record before updating the site. A
later deployment failure does not roll back the record. Inspect the record and
deployment state before retrying publication. You do not need to repeat
measurement just because publication failed.

The publisher deploys the shared `albedo-perf` site with `wispctl --spa`. Its
hosting setup serves `index.html` for run paths, and the app resolves the route.
Per-run records do not require per-run assets or a growing deployment manifest.

[`publish.should_deploy`](publish.py) permits changed assets only for push or
manual events on `main`. The publisher hashes served assets into `version.json`,
compares the hosted version, and waits for the new version after deployment. PRs
and other branches do not satisfy that predicate. That predicate is a local
deployment rule, not a substitute for credential or hosting permissions.

The code has no deployment lock or commit-freshness check. Two eligible jobs can
race, and an older job can deploy after a newer one unless external
orchestration prevents it.

Earlier runs used separate `albedo-perf-<sha7>` sites with `data/run.json`. The
deployment history records those legacy sites as still present, with records
readable by the shared app. Before removing one, verify its current existence,
ownership, and replacement record. To delete a legacy site manually, run:

```sh
wispctl site delete okami.mom --site albedo-perf-<sha7> --yes
```

That command deletes a hosted site and is not part of normal report publication.

## Find a report

[`routes.js`](routes.js) defines the routes and ambiguity handling:

- `/` lists fetched runs newest first, 40 per displayed page, with main-push and
  failure markers and links to PDS records.
- `/<sha-prefix>/` opens a run, including a rerun suffix when present. An
  ambiguous commit prefix shows choices.
- `/main/` selects the newest main-push commit among fetched records.

The browser loads up to 20 record pages of 100 records each, and all routes and
charts resolve against that fetched set. Records outside that set can be absent
even when addressed by full SHA. Because record keys are SHA-based, omitted
records are not necessarily the oldest. Neither `/main/` nor the history view
guarantees complete repository history, and the truncation message marks that
limit explicitly.

The app reads summaries for comparisons and fetches the selected run's result
blob. Records of retired live runs stay in their own collection and are not read
by this app.

## Interpret a report

[`app.js`](app.js) renders the gate verdict, metric tiles, scenario details,
comparisons, and history. Its metric definitions determine which tiles appear,
including conditional kernel, forked-kernel, and disk metrics. Tiles use decimal
units, show budget bars, and expose exact values and noise in tooltips.

Sparklines appear once at least three fetched main runs are available. The
per-turn tile uses retained BEAM growth as its gate and process-memory growth as
a secondary observation. Scenario cards show retained memory, per-turn peaks,
and request bytes, with raw values available separately.

The recorded gate verdict uses the composite per-metric baseline. The comparison
picker instead selects another run's summary. Its default is a listed main
record matching the result's top-level `baseCommit`, when available. That record
can be a rerun with different values and cannot represent every component of a
composite baseline. Changing the picker changes displayed comparisons, not the
gate decision.

The `change` function controls displayed movement:

- A single-sample comparison needs at least a 5% move.
- With zero noise, any nonzero change counts.
- Otherwise the change must exceed three times the larger noise and reach at
  least 1%.

"What moved" uses that rule, and red arrows indicate a failed gate metric. The
history chart uses fetched main records, metric tabs, a three-MAD noise band,
and nearby budgets. It does not recover records omitted by the listing cap.

[`render.py`](render.py) pins Apache ECharts 6.1.0 from jsDelivr with an SRI
hash. The recorded provenance is the `dist/echarts.min.js` npm-tarball asset,
checked against the registry's SHA-512. That provenance records the original
verification, not a new check of current CDN bytes. Charts use canvas and the
built-in default and dark themes, following `prefers-color-scheme`. When
JavaScript is disabled, the page explains that JavaScript is required.

## Browser caching and deployment observations

The app bypasses the browser HTTP cache for PDS fetches and uses its own Cache
API storage. It caches DID resolution for one day, record listings for one
minute, and content-addressed blobs until newer blobs displace them from the
12-entry cache. Those constants and cache-failure behavior live in
[`app.js`](app.js).

The recorded deployment observation used reference PDS 0.5.38 behind Cloudflare.
From `sites.wisp.place`, both `listRecords` and `getBlob` returned
`Access-Control-Allow-Origin: *` and no rate-limit headers. The recorded
reference-PDS limit, when enabled, was 3,000 requests per five minutes per IP.
These are observations of that deployment, not guarantees made by the report
application.

The cache-bypass behavior comes from a Chrome observation. The PDS sent CORS
headers only when a request included `Origin` and returned `Vary: Origin`, yet
Chrome reused a response cached for another origin and failed the fetch. Keep
that rationale when changing caching. It does not establish identical behavior
across browser or PDS versions.

With one record page, a cold run view sends three data requests for DID
resolution, record listing, and blob retrieval. Fresh working caches can reduce
those to zero. These counts exclude HTML, assets, and CDN requests. More record
pages, expired or unavailable caches, and an explicit PDS endpoint change the
count.

## Preview locally

Run the preview server from the repository root:

```sh
python3 perf/report/render.py /tmp/albedo-perf-site --serve 8765
```

Open `http://127.0.0.1:8765/`. The local server uses the same SPA fallback. By
default, the page reads real public records. Pass `--did` and `--pds` to select
another repository or a local mock PDS. Local serving does not itself publish
records or deploy assets.

## Publish an existing result

With `wispctl` on `PATH` and `WISP_APP_PASSWORD` in the environment, publish a
saved replay result:

```sh
python3 perf/report/publish.py replay /path/to/replay-results.json
```

Running `publish.py` writes a blob and record. Shared-site deployment depends on
the event and ref embedded in the result, so inspect that metadata before
running it. The publisher refuses incomplete results without gated metrics.

To update only shared assets for the main deployment, run:

```sh
python3 perf/report/publish.py site --event push --ref refs/heads/main
```

## Verify changes

The [report tests](report_test.py) cover baseline selection, publication guards,
safe generated content, and routing. The
[measurement contract tests](../contract_test.py) cover metric comparisons and
output-secret scanning. Use those owners when changing behavior. Do not add
tests that assert this document's wording.
