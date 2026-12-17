# albedo.sh

The site project publishes Albedo's landing page and builds user documentation
as static HTML. These entrypoints make up the site project:

- [`index.html`](index.html) is the landing page with local assets and fonts.
- [`build-docs.mjs`](build-docs.mjs) builds pages from
  [`docs/`](../docs/readme.md) and `extensions/*/guide.md` into `site/docs/`,
  with a Pagefind index and the API reference.
- [`package.json`](package.json) defines `npm run docs` to build the docs and
  `npm run dev` to preview the site through [`vite.config.js`](vite.config.js).

## Build and deployment

Run `npm ci` and `npm run docs` in `site/` before deploying. Every Markdown file
in `docs/` and `extensions/*/guide.md` needs a sidebar entry in
[`build-docs.mjs`](build-docs.mjs), or the build fails.

`npm run dev` serves `/` and `/docs/`, rebuilds on doc or extension guide
changes, and reports build errors in Vite's overlay.
[`docs-lake.js`](docs-lake.js) draws the docs background, and pages follow the
system color scheme. The landing page uses Paper Mono under the
[OFL](fonts/OFL.txt), and it shows static images when JavaScript is disabled.

[The docs workflow](../.tangled/workflows/docs.yml) runs on pushes to `main`.
The workflow runs [`test/checks/docs_drift.py`](../test/checks/docs_drift.py),
builds the site, and deploys with `WISPCTL_APP_PASSWORD`. To deploy manually,
run `wispctl deploy okami.mom --path site --site albedo --yes` from the
repository root. [`.wispignore`](.wispignore) excludes sources and
`node_modules`.
