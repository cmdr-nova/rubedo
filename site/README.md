# albedo.sh

The site project publishes Albedo's landing page and its user documentation with
[Astro](https://astro.build). `npm run build` writes the whole site to
`site/dist/`, and `npm run dev` serves it while it rebuilds pages as their
Markdown changes.

- [`src/pages/index.html`](src/pages/index.html) is the landing page. Astro
  copies it unchanged, and its fonts and images sit in [`public/`](public/).
- [`src/docs/nav.mjs`](src/docs/nav.mjs) lists the docs pages in sidebar order.
  Every Markdown file in [`docs/`](../docs/readme.md) and
  `extensions/*/guide.md` needs an entry, or the build fails.
- [`src/docs/loader.mjs`](src/docs/loader.mjs) reads those pages, and
  [`src/docs/render.mjs`](src/docs/render.mjs) renders them with
  [Words](https://diffs.com/docs#words), highlights code with Shiki, and
  rewrites repository links for the site.
- [`src/docs/Docs.astro`](src/docs/Docs.astro) lays out each page and serves its
  screenshots as WebP in the widths a screen needs. A `<name>-light.png` beside
  `<name>.png` is shown in light mode.
- [`src/docs/integration.mjs`](src/docs/integration.mjs) builds the Pagefind
  search index and the API reference from
  [`scripts/api-reference.py`](../scripts/api-reference.py). In dev it builds
  both on request.

[`src/docs/lake.js`](src/docs/lake.js) draws the docs background, and pages
follow the system color scheme. The landing page uses Paper Mono under the
[OFL](public/fonts/OFL.txt), and it shows static images when JavaScript is
disabled.

## Build and deployment

Run `npm ci` and `npm run build` in `site/` before deploying. Regenerate
`package-lock.json` without a `node_modules/` directory, or `npm ci` fails on
Linux for optional packages the lock leaves out.

[The docs workflow](../.tangled/workflows/docs.yml) runs on pushes to `main`.
The workflow runs [`test/checks/docs_drift.py`](../test/checks/docs_drift.py),
builds the site, and deploys `site/dist` with `WISPCTL_APP_PASSWORD`. To deploy
manually, run `wispctl deploy okami.mom --path site/dist --site albedo --yes`
from the repository root.
